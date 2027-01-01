defmodule Ixway.CodexStubProvider do
  @moduledoc """
  A local stub upstream speaking the OpenAI **Responses** wire format — the
  only dialect Codex CLI talks.

  The event sequence below is not invented from the spec: it is the sequence
  a real `codex exec` (0.147.0) was driven through while this dialect was
  built, and Codex rendered its output from it. That matters because the
  ordering is load-bearing in a way the schema does not express — omitting
  `response.content_part.added` makes Codex discard every text delta while
  still returning HTTP 200 over well-formed SSE, so a stub that skipped it
  would pass a byte-level test and still describe a client that shows the
  user nothing.

  Usage rides on the terminal frame's nested `response.usage`, not on the
  frame itself, and `input_tokens` *includes* `cached_tokens` — the
  discriminator this dialect shares with Chat Completions.
  """

  @behaviour Plug

  import Plug.Conn

  @usage ~s({"input_tokens":25000,"input_tokens_details":{"cached_tokens":24000},) <>
           ~s("output_tokens":40,"output_tokens_details":{"reasoning_tokens":30},) <>
           ~s("total_tokens":25040})

  @item ~s({"id":"msg_stub","type":"message","status":"completed","role":"assistant",) <>
          ~s("content":[{"type":"output_text","text":"Hello","annotations":[]}]})

  @happy_json ~s({"id":"resp_stub","object":"response","status":"completed",) <>
                ~s("model":"gpt-5-codex","output":[#{@item}],"usage":#{@usage}})

  # Written out as literal frames rather than built by a helper: Responses
  # SSE carries *both* an `event:` and a `data:` line, and the pairing is the
  # part a reader needs to see.
  @stream_chunks [
    ~s(event: response.created\ndata: {"type":"response.created","sequence_number":0,"response":{"id":"resp_stub","object":"response","status":"in_progress","model":"gpt-5-codex","output":[]}}\n\n),
    ~s(event: response.output_item.added\ndata: {"type":"response.output_item.added","sequence_number":1,"output_index":0,"item":{"id":"msg_stub","type":"message","status":"in_progress","role":"assistant","content":[]}}\n\n),
    ~s(event: response.content_part.added\ndata: {"type":"response.content_part.added","sequence_number":2,"item_id":"msg_stub","output_index":0,"content_index":0,"part":{"type":"output_text","text":"","annotations":[]}}\n\n),
    ~s(event: response.output_text.delta\ndata: {"type":"response.output_text.delta","sequence_number":3,"item_id":"msg_stub","output_index":0,"content_index":0,"delta":"Hel"}\n\n),
    ~s(event: response.output_text.delta\ndata: {"type":"response.output_text.delta","sequence_number":4,"item_id":"msg_stub","output_index":0,"content_index":0,"delta":"lo"}\n\n),
    ~s(event: response.output_text.done\ndata: {"type":"response.output_text.done","sequence_number":5,"item_id":"msg_stub","output_index":0,"content_index":0,"text":"Hello"}\n\n),
    ~s(event: response.content_part.done\ndata: {"type":"response.content_part.done","sequence_number":6,"item_id":"msg_stub","output_index":0,"content_index":0,"part":{"type":"output_text","text":"Hello","annotations":[]}}\n\n),
    ~s(event: response.output_item.done\ndata: {"type":"response.output_item.done","sequence_number":7,"output_index":0,"item":#{@item}}\n\n),
    ~s(event: response.completed\ndata: {"type":"response.completed","sequence_number":8,"response":{"id":"resp_stub","object":"response","status":"completed","model":"gpt-5-codex","output":[#{@item}],"usage":#{@usage}}}\n\n)
  ]

  # A stream cut off after the first delta: no terminal frame, so no usage.
  # The unknown-usage trigger on this dialect.
  @stream_chunks_interrupted Enum.take(@stream_chunks, 4)

  # What the real ChatGPT Codex backend sends: the terminal frame echoes the
  # whole request's tool list back inside `response`, so the frame runs to
  # tens of kilobytes and `event: response.completed` ends up far from the
  # end of the body. Captured live — a completed turn was settling as
  # `interrupted` because the terminator check only sniffed the last 2KB.
  @fat_completion_padding String.duplicate("x", 8192)

  @stream_chunks_fat_completion Enum.take(@stream_chunks, 8) ++
                                  [
                                    ~s(event: response.completed\ndata: {"type":"response.completed","sequence_number":8,"response":{"id":"resp_stub","object":"response","status":"completed","model":"gpt-5-codex","instructions":"#{@fat_completion_padding}","output":[#{@item}],"usage":#{@usage}}}\n\n)
                                  ]

  @error_401 ~s({"error":{"message":"Incorrect API key provided.",) <>
               ~s("type":"invalid_request_error","param":null,"code":"invalid_api_key"}})

  @error_429 ~s({"error":{"message":"Rate limit reached.",) <>
               ~s("type":"rate_limit_error","param":null,"code":"rate_limit_exceeded"}})

  @doc "The successful stream framed with bare CR line endings."
  def bare_cr_stream_chunks, do: Enum.map(@stream_chunks, &String.replace(&1, "\n", "\r"))

  @doc "A free-form Codex exec call, including its namespace and literal program."
  def custom_stream_chunks do
    item = %{
      "id" => "ctc_exec",
      "type" => "custom_tool_call",
      "status" => "completed",
      "call_id" => "call_exec",
      "name" => "exec",
      "namespace" => "functions",
      "input" => "const result = await tools.exec_command({cmd: \"pwd\"});\ntext(result);"
    }

    [
      {"response.created", %{"response" => %{"id" => "resp_custom", "output" => []}}},
      {"response.output_item.added",
       %{
         "output_index" => 0,
         "item" => Map.merge(item, %{"status" => "in_progress", "input" => ""})
       }},
      {"response.custom_tool_call_input.delta",
       %{"output_index" => 0, "item_id" => item["id"], "delta" => item["input"]}},
      {"response.custom_tool_call_input.done",
       %{"output_index" => 0, "item_id" => item["id"], "input" => item["input"]}},
      {"response.output_item.done", %{"output_index" => 0, "item" => item}},
      {"response.completed",
       %{
         "response" => %{
           "id" => "resp_custom",
           "status" => "completed",
           "output" => [item],
           "usage" => Jason.decode!(@usage)
         }
       }}
    ]
    |> Enum.with_index()
    |> Enum.map(fn {{event, data}, sequence} ->
      "event: #{event}\ndata: " <>
        Jason.encode!(Map.merge(data, %{"type" => event, "sequence_number" => sequence})) <>
        "\n\n"
    end)
  end

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, config) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)
    scenario = scenario(config, body)

    if pid = config[:notify] do
      send(
        pid,
        {:codex_stub_hit, scenario,
         %{path: conn.request_path, headers: conn.req_headers, body: body}}
      )
    end

    respond(conn, scenario)
  end

  defp scenario(config, body) do
    cond do
      scenario = config[:always] -> scenario
      match?({:ok, %{"stream" => true}}, Jason.decode(body)) -> "happy-stream"
      true -> "happy-json"
    end
  end

  defp respond(conn, "happy-json") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @happy_json)
  end

  defp respond(conn, "happy-stream"), do: stream(conn, @stream_chunks)
  defp respond(conn, "bare-cr-stream"), do: stream(conn, bare_cr_stream_chunks())
  defp respond(conn, "custom-stream"), do: stream(conn, custom_stream_chunks())

  defp respond(conn, "failed-stream") do
    stream(conn, [
      ~s(event: response.failed\ndata: {"type":"response.failed","response":{"id":"resp_failed","status":"failed","output":[],"error":{"code":"server_error","message":"synthetic failure"}}}\n\n)
    ])
  end

  defp respond(conn, "error-stream") do
    stream(conn, [
      ~s(event: error\ndata: {"type":"error","code":"server_error","message":"synthetic failure"}\n\n)
    ])
  end

  defp respond(conn, "incomplete-stream") do
    stream(conn, [
      ~s(event: response.incomplete\ndata: {"type":"response.incomplete","response":{"id":"resp_limit","status":"incomplete","output":[],"incomplete_details":{"reason":"max_output_tokens"},"usage":#{@usage}}}\n\n)
    ])
  end

  defp respond(conn, "interrupted-stream"), do: stream(conn, @stream_chunks_interrupted)

  defp respond(conn, "torn-terminal") do
    stream(conn, @stream_chunks_interrupted ++ ["event: response.completed\ndata: {"])
  end

  defp respond(conn, "fat-completion"), do: stream(conn, @stream_chunks_fat_completion)

  defp respond(conn, "401") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(401, @error_401)
  end

  defp respond(conn, "429") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(429, @error_429)
  end

  defp stream(conn, chunks) do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    Enum.reduce_while(chunks, conn, fn chunk, conn ->
      case chunk(conn, chunk) do
        {:ok, conn} -> {:cont, conn}
        {:error, :closed} -> {:halt, conn}
      end
    end)
  end

  @doc "Starts the stub on an ephemeral loopback port, returning its base URL."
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
