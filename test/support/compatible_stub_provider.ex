defmodule Ixway.CompatibleStubProvider do
  @moduledoc """
  A local upstream that answers with fixture bytes for whichever wire a
  request names by path: `.../chat/completions`, `.../messages` or
  `.../responses`. Used by the OpenAI-compatible provider contract tests
  (`IxwayWeb.Plugs.GatewayOpenAICompatibleTest`) so each provider's quirk
  profile is served exactly as its fixture spells it.

  Options, each optional:

  - `:chat`, `:messages`, `:responses` — `%{stream: bytes, json: bytes,
    status: integer}` for that wire. A stream fixture is sent one SSE event
    (or comment) per HTTP chunk, as a provider would.
  - `:replay` — the same map, served instead when the request carries a tool
    result (an OpenAI `tool` message or an Anthropic `tool_result` block).

  Every hit sends `{:compatible_hit, %{path, query, headers, raw, body}}` to
  `:notify`. This is protocol evidence about Ixway, not about any provider.
  """
  @behaviour Plug
  import Plug.Conn

  @fixtures Path.expand("fixtures/openai_compatible", __DIR__)

  @doc "Reads one fixture by file name."
  @spec fixture(name :: String.t()) :: binary()
  def fixture(name), do: File.read!(Path.join(@fixtures, name))

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, opts) do
    {:ok, raw, conn} = read_body(conn, length: 10_000_000)
    body = Jason.decode!(raw)

    send(
      opts.notify,
      {:compatible_hit,
       %{
         path: conn.request_path,
         query: conn.query_string,
         headers: conn.req_headers,
         raw: raw,
         body: body
       }}
    )

    case wire(conn.request_path) do
      nil -> send_resp(conn, 404, ~s({"error":{"message":"no such route"}}))
      wire -> respond(conn, answer(opts, wire, body), body["stream"] == true)
    end
  end

  defp wire(path) do
    cond do
      String.ends_with?(path, "/chat/completions") -> :chat
      String.ends_with?(path, "/messages") -> :messages
      String.ends_with?(path, "/responses") -> :responses
      true -> nil
    end
  end

  defp answer(opts, wire, body) do
    if replay?(body) and Map.has_key?(opts, :replay),
      do: opts.replay,
      else: Map.get(opts, wire) || %{status: 404, json: ~s({"error":{"message":"no fixture"}})}
  end

  defp replay?(body) do
    Enum.any?(body["messages"] || [], fn message ->
      message["role"] == "tool" or
        (is_list(message["content"]) and
           Enum.any?(message["content"], &match?(%{"type" => "tool_result"}, &1)))
    end)
  end

  defp respond(conn, %{stream: stream} = answer, true) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(Map.get(answer, :status, 200))

    stream
    |> events()
    |> Enum.reduce_while(conn, fn event, conn ->
      case chunk(conn, event) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  defp respond(conn, answer, _stream?) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(Map.get(answer, :status, 200), Map.get(answer, :json, ""))
  end

  # One SSE frame per chunk; the frame's own blank-line terminator stays on it.
  defp events(stream) do
    stream
    |> String.split(~r/(?<=\n\n)/)
    |> Enum.reject(&(&1 == ""))
  end

  @doc "Starts the stub on an ephemeral loopback port and returns its origin."
  @spec start(keyword()) :: String.t()
  def start(opts) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, opts}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
