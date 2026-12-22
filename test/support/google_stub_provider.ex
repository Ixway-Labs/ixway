defmodule Ixway.GoogleStubProvider do
  @moduledoc """
  A local Gemini-wire upstream used to prove Ixway selects ReqLLM's native
  provider transport rather than sending every translated request as OpenAI.
  """

  @behaviour Plug

  import Plug.Conn

  @non_stream %{
    "candidates" => [
      %{
        "content" => %{"role" => "model", "parts" => [%{"text" => "Hello"}]},
        "finishReason" => "STOP",
        "index" => 0
      }
    ],
    "usageMetadata" => %{
      "promptTokenCount" => 12,
      "candidatesTokenCount" => 3,
      "totalTokenCount" => 15
    }
  }

  @stream_events [
    %{
      "candidates" => [
        %{"content" => %{"role" => "model", "parts" => [%{"text" => "Hel"}]}, "index" => 0}
      ]
    },
    %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => "lo"}]},
          "finishReason" => "STOP",
          "index" => 0
        }
      ],
      "usageMetadata" => %{
        "promptTokenCount" => 12,
        "candidatesTokenCount" => 3,
        "totalTokenCount" => 15
      }
    }
  ]

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, config) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)

    if pid = config[:notify] do
      send(
        pid,
        {:google_stub_hit,
         %{
           path: conn.request_path,
           query: conn.query_string,
           headers: conn.req_headers,
           body: body
         }}
      )
    end

    if String.ends_with?(conn.request_path, ":streamGenerateContent") do
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)
      |> stream_events()
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(@non_stream))
    end
  end

  defp stream_events(conn) do
    Enum.reduce_while(@stream_events, conn, fn event, conn ->
      case chunk(conn, ["data: ", Jason.encode!(event), "\n\n"]) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  @doc "Starts the Gemini-wire stub on an ephemeral loopback port."
  @spec start(keyword()) :: String.t()
  def start(opts \\ []) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, opts}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
