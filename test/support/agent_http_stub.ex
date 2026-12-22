defmodule Ixway.AgentHTTPStub do
  @moduledoc """
  A real socket for the native Lemieux/ReqLLM integration contract.

  Speaks both dialects ixway sends: Anthropic's `/v1/messages` event stream by
  default, and OpenAI Chat Completions chunks under `dialect: :openai`. Both
  answer with the three gateway identity headers, so what an adapter reads off
  a response is exercised over a socket rather than asserted about a struct.
  """
  def init(opts), do: opts

  def call(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    body = Jason.decode!(body)
    send(opts[:owner], {:agent_http_request, conn.req_headers, body})
    send(opts[:owner], {:agent_http_path, conn.request_path})
    if opts[:notify], do: send(opts[:owner], opts[:notify])
    reply = Keyword.get(opts, :reply, "hello")
    request_id = Keyword.get(opts, :request_id, "00000000-0000-4000-8000-000000000001")

    conn =
      conn
      |> Plug.Conn.put_resp_header("x-ixway-request-id", request_id)
      |> disclose_model(Keyword.get(opts, :resolved_model, body["model"]))
      |> Plug.Conn.put_resp_header("x-ixway-resolved-backend", "agent-stub")

    if status = opts[:status] do
      conn
      |> Plug.Conn.put_resp_header("retry-after", "17")
      |> Plug.Conn.send_resp(
        status,
        Jason.encode!(%{error: %{message: "refused", type: "rate_limit_error"}})
      )
    else
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_resp(
        200,
        stream(Keyword.get(opts, :dialect, :anthropic), body, reply, opts)
      )
    end
  end

  # `resolved_model: false` is the endpoint that discloses nothing, which is
  # every OpenAI-compatible engine that is not a gateway.
  defp disclose_model(conn, false), do: conn

  defp disclose_model(conn, model),
    do: Plug.Conn.put_resp_header(conn, "x-ixway-resolved-model", model)

  defp stream(:openai, body, reply, opts) do
    usage =
      Keyword.get(opts, :usage, %{prompt_tokens: 10, completion_tokens: 2, total_tokens: 12})

    chunks = [
      %{model: body["model"], choices: [%{index: 0, delta: %{role: "assistant", content: ""}}]},
      %{model: body["model"], choices: [%{index: 0, delta: %{content: reply}}]},
      %{
        model: body["model"],
        choices: [%{index: 0, delta: %{}, finish_reason: "stop"}],
        usage: usage
      }
    ]

    Enum.map_join(chunks, "", &("data: " <> Jason.encode!(&1) <> "\n\n")) <> "data: [DONE]\n\n"
  end

  defp stream(:anthropic, body, reply, opts) do
    events = [
      {"message_start",
       %{
         message: %{
           id: "msg_test",
           type: "message",
           role: "assistant",
           model: body["model"],
           content: [],
           usage: Keyword.get(opts, :usage, %{input_tokens: 10, output_tokens: 0})
         }
       }},
      {"content_block_start", %{index: 0, content_block: %{type: "text", text: ""}}},
      {"content_block_delta", %{index: 0, delta: %{type: "text_delta", text: reply}}},
      {"content_block_stop", %{index: 0}},
      {"message_delta", %{delta: %{stop_reason: "end_turn"}, usage: %{output_tokens: 2}}},
      {"message_stop", %{}}
    ]

    Enum.map_join(events, "", fn {type, data} ->
      "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"
    end)
  end
end
