defmodule Ixway.NvidiaStubProvider do
  @moduledoc """
  Local hosted-NIM-shaped chat fixture. This is protocol evidence, not a claim
  that a NVIDIA account or a particular hosted model has been qualified.
  """
  @behaviour Plug
  import Plug.Conn

  @model "nvidia/llama-3.3-nemotron-super-49b-v1"
  @usage %{"prompt_tokens" => 100, "completion_tokens" => 9, "total_tokens" => 109}

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, opts) do
    {:ok, raw, conn} = read_body(conn)
    body = Jason.decode!(raw)

    send(
      opts.notify,
      {:nvidia_hit, %{path: conn.request_path, headers: conn.req_headers, body: body}}
    )

    if conn.request_path == "/v1/chat/completions",
      do: respond(conn, body, opts),
      else: send_resp(conn, 404, "wrong hosted path")
  end

  defp respond(conn, _body, %{scenario: {:error, status, code}}) do
    conn
    |> put_resp_header("retry-after", "7")
    |> put_resp_content_type("application/json")
    |> send_resp(
      status,
      Jason.encode!(%{"error" => %{"message" => code, "type" => code, "code" => code}})
    )
  end

  defp respond(conn, body, opts) do
    replay? = Enum.any?(body["messages"] || [], &(&1["role"] == "tool"))
    scenario = if replay?, do: :answer, else: opts.scenario

    if body["stream"],
      do: stream_response(conn, scenario, opts[:paced]),
      else: buffered_response(conn, scenario)
  end

  defp stream_response(conn, scenario, paced?) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    Enum.reduce_while(chunks(scenario), conn, fn bytes, conn ->
      # Model generation pace: lets a disconnect stop consumption between
      # actual HTTP chunks instead of coalescing the whole fixture into one.
      if paced?, do: Process.sleep(10)

      case chunk(conn, bytes) do
        {:ok, next} -> {:cont, next}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  defp buffered_response(conn, scenario) do
    response = %{
      "id" => "nim-fixture",
      "object" => "chat.completion",
      "created" => 0,
      "model" => @model,
      "usage" => @usage,
      "choices" => [
        %{"index" => 0, "message" => message(scenario), "finish_reason" => finish(scenario)}
      ]
    }

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(response))
  end

  defp message(:tools),
    do: %{"role" => "assistant", "content" => nil, "tool_calls" => [tool_call()]}

  defp message(_scenario),
    do: %{
      "role" => "assistant",
      "content" => "Paris",
      "reasoning_content" => "Check the capital."
    }

  defp tool_call do
    %{
      "id" => "call_capital",
      "type" => "function",
      "function" => %{"name" => "lookup_capital", "arguments" => ~s({"country":"France"})}
    }
  end

  defp chunks(:interrupted), do: [event(%{"content" => "Par"})]

  defp chunks(scenario) do
    deltas =
      case scenario do
        :tools ->
          [
            %{
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "call_capital",
                  "type" => "function",
                  "function" => %{"name" => "lookup_capital", "arguments" => ""}
                }
              ]
            },
            %{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => ~s({"country":)}}]},
            %{"tool_calls" => [%{"index" => 0, "function" => %{"arguments" => ~s("France"})}}]}
          ]

        _ ->
          [
            %{"reasoning_content" => "Check the "},
            %{"reasoning_content" => "capital."},
            %{"content" => "Par"},
            %{"content" => "is"}
          ]
      end

    Enum.map(deltas, &event/1) ++
      [
        event(%{}, finish(scenario)),
        "data: " <>
          Jason.encode!(%{
            "id" => "nim-fixture",
            "object" => "chat.completion.chunk",
            "model" => @model,
            "choices" => [],
            "usage" => @usage
          }) <> "\n\n",
        "data: [DONE]\n\n"
      ]
  end

  defp event(delta, finish \\ nil) do
    "data: " <>
      Jason.encode!(%{
        "id" => "nim-fixture",
        "object" => "chat.completion.chunk",
        "created" => 0,
        "model" => @model,
        "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]
      }) <> "\n\n"
  end

  defp finish(:tools), do: "tool_calls"
  defp finish(:length), do: "length"
  defp finish(_), do: "stop"

  @spec start(keyword()) :: String.t()
  def start(opts) do
    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: {__MODULE__, opts}, scheme: :http, ip: :loopback, port: 0},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}/v1"
  end
end
