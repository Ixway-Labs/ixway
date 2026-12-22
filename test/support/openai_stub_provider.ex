defmodule Ixway.OpenAIStubProvider do
  @moduledoc """
  A local stub upstream speaking the OpenAI Chat Completions wire format,
  served by Bandit on an ephemeral port — the translation-path counterpart of
  `Ixway.StubProvider` (which speaks Anthropic and stays untouched).

  Scenario selection: a forced `:always` mode set at start, else happy-path
  based on the body's `stream` flag. ReqLLM builds upstream headers itself,
  so header-based scenario selection is not available on this path.

  Every hit sends `{:openai_stub_hit, scenario, %{path, headers, body}}` to
  the `:notify` pid so tests can assert on exactly what reached upstream —
  notably that `stream_options.include_usage` was injected and that the
  dummy `api_key` arrived instead of a host env fallback.
  """

  @behaviour Plug

  import Plug.Conn

  @usage ~s({"prompt_tokens":100,"completion_tokens":9,"total_tokens":109,) <>
           ~s("prompt_tokens_details":{"cached_tokens":60}})

  # The Responses wire, for a backend whose surface is `/v1/responses` rather
  # than `/v1/chat/completions` — the shape a Codex backend answers with, and
  # the only scenario where asserting the *request* items (`function_call`,
  # `function_call_output`) is meaningful (ADR-0113).
  @happy_responses ~s({"id":"resp-stub","object":"response","created_at":0,) <>
                     ~s("status":"completed","model":"gpt-5-codex","output":) <>
                     ~s([{"type":"message","role":"assistant","status":"completed",) <>
                     ~s("content":[{"type":"output_text","text":"Hello"}]}],) <>
                     ~s("usage":{"input_tokens":100,"output_tokens":9,"total_tokens":109,) <>
                     ~s("input_tokens_details":{"cached_tokens":60}}})

  @happy_json ~s({"id":"chatcmpl-stub","object":"chat.completion","created":0,) <>
                ~s("model":"llama-3.1-8b","choices":[{"index":0,"message":) <>
                ~s({"role":"assistant","content":"Hello"},"finish_reason":"stop"}],) <>
                ~s("usage":#{@usage}})

  @happy_cache_write_json ~s({"id":"chatcmpl-stub","object":"chat.completion","created":0,) <>
                            ~s("model":"llama-3.1-8b","choices":[{"index":0,"message":) <>
                            ~s({"role":"assistant","content":"Hello"},"finish_reason":"stop"}],) <>
                            ~s("usage":{"prompt_tokens":100,"completion_tokens":9,"total_tokens":109,) <>
                            ~s("prompt_tokens_details":{"cached_tokens":60,"cache_write_tokens":20}}})

  # The legacy text-completions shape (`/v1/completions`): choices carry
  # `text`, not `message`; the usage object is identical.
  @happy_completion ~s({"id":"cmpl-stub","object":"text_completion","created":0,) <>
                      ~s("model":"llama-3.1-8b","choices":[{"index":0,"text":"Hello",) <>
                      ~s("logprobs":null,"finish_reason":"stop"}],"usage":#{@usage}})

  # Legacy completions streams the same way chat does — `text_completion`
  # objects rather than `chat.completion.chunk`, terminated by the same
  # `[DONE]` sentinel. That shared sentinel is why ADR-0036's ingress-label
  # split had to teach the interruption check both labels: settle these on
  # Anthropic's `message_stop` and every completed streamed turn prices as
  # waste.
  @completion_stream_chunks [
    ~s(data: {"id":"cmpl-stub","object":"text_completion","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"text":"Hel","finish_reason":null}]}\n\n),
    ~s(data: {"id":"cmpl-stub","object":"text_completion","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"text":"lo","finish_reason":"stop"}],"usage":#{@usage}}\n\n),
    "data: [DONE]\n\n"
  ]

  @stream_chunks [
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"role":"assistant","content":"Hel"},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"content":"lo"},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[],"usage":#{@usage}}\n\n),
    "data: [DONE]\n\n"
  ]

  # A reasoning model: thinking arrives as `reasoning_content` deltas, spaced
  # out, before any visible text. A client that did not ask to see reasoning
  # sees nothing until the text, so without a keepalive it sees nothing at
  # all for that long (ADR-0175, ADR-0197).
  @reasoning_chunk ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"reasoning_content":"thinking "},"finish_reason":null}]}\n\n)

  # An upstream that ignores stream_options.include_usage: the final usage
  # chunk never arrives (the unknown-usage trigger under test).
  @stream_chunks_no_usage [
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"role":"assistant","content":"Hel"},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"content":"lo"},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n),
    "data: [DONE]\n\n"
  ]

  # Two parallel tool calls with interleaved argument fragments — OpenAI's
  # `index` is the only correlation key.
  @stream_chunks_tools [
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"get_weather"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_b","type":"function","function":{"name":"get_time"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"city\\":"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\\"tz\\":"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"SF\\"}"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\\"PST\\"}"}}]},"finish_reason":null}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n),
    ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[],"usage":#{@usage}}\n\n),
    "data: [DONE]\n\n"
  ]

  # A turn cut off by max_tokens. `finish_reason: "length"` is the only
  # truncation spelling the OpenAI wire has, and dialects that distinguish a
  # truncated turn from a finished one (Responses, whose terminal frame
  # differs) have to read it.
  @json_length ~s({"id":"chatcmpl-stub","object":"chat.completion","created":0,) <>
                 ~s("model":"llama-3.1-8b","choices":[{"index":0,"message":) <>
                 ~s({"role":"assistant","content":"Hello"},"finish_reason":"length"}],) <>
                 ~s("usage":#{@usage}})

  # A response with no usage object at all (some OpenAI-compatible servers).
  @json_no_usage ~s({"id":"chatcmpl-stub","object":"chat.completion","created":0,) <>
                   ~s("model":"llama-3.1-8b","choices":[{"index":0,"message":) <>
                   ~s({"role":"assistant","content":"Hello"},"finish_reason":"stop"}]})

  # DeepSeek's cache accounting shape:
  # prompt_tokens includes the cache hits, reported under different keys.
  @deepseek_usage ~s({"prompt_tokens":100,"completion_tokens":9,"total_tokens":109,) <>
                    ~s("prompt_cache_hit_tokens":60,"prompt_cache_miss_tokens":40})

  @deepseek_json ~s({"id":"chatcmpl-stub","object":"chat.completion","created":0,) <>
                   ~s("model":"llama-3.1-8b","choices":[{"index":0,"message":) <>
                   ~s({"role":"assistant","content":"Hello"},"finish_reason":"stop"}],) <>
                   ~s("usage":#{@deepseek_usage}})

  @error_400_context ~s({"error":{"message":"This model's maximum context length is 8192 ) <>
                       ~s(tokens. However, your messages resulted in 10000 tokens. ) <>
                       ~s(Please reduce the length of the messages.",) <>
                       ~s("type":"invalid_request_error","param":"messages",) <>
                       ~s("code":"context_length_exceeded"}})

  @error_401 ~s({"error":{"message":"Incorrect API key provided: unused.",) <>
               ~s("type":"invalid_request_error","param":null,"code":"invalid_api_key"}})

  # The embeddings wire (`/v1/embeddings`), spaced unusually on purpose: a
  # relay that re-encoded it would lose the spacing, so byte equality with
  # `embeddings_json/0` proves passthrough (ADR-0293). OpenAI reports
  # `prompt_tokens` and `total_tokens` only; an embedding generates nothing.
  @happy_embeddings ~s({"object": "list", "data": [{"object": "embedding", "index": 0, ) <>
                      ~s("embedding": [0.0023064255, -0.009327292, 0.015797347]}], ) <>
                      ~s("model": "text-embedding-stub", ) <>
                      ~s("usage": {"prompt_tokens": 8, "total_tokens": 8}})

  @embeddings_no_usage ~s({"object":"list","data":[{"object":"embedding","index":0,) <>
                         ~s("embedding":[0.5,0.25]}],"model":"text-embedding-stub"})

  @error_429 ~s({"error":{"message":"Rate limit reached for requests","type":"requests",) <>
               ~s("param":null,"code":"rate_limit_exceeded"}})

  @doc "The exact bytes the happy embeddings scenario answers with."
  @spec embeddings_json() :: String.t()
  def embeddings_json, do: @happy_embeddings

  @doc "The exact bytes the rate-limited scenario answers with."
  @spec error_429_json() :: String.t()
  def error_429_json, do: @error_429

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, config) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)
    scenario = scenario(config, conn.request_path, body)

    if pid = config[:notify] do
      send(
        pid,
        {:openai_stub_hit, scenario,
         %{path: conn.request_path, headers: conn.req_headers, body: body}}
      )
    end

    # Simulated upstream queueing before the status line, not test
    # synchronization — the same carve-out `Ixway.Bench.StubProvider`'s
    # profile latency has.
    if delay = config[:delay_ms], do: Process.sleep(delay)

    respond(conn, scenario)
  end

  defp scenario(config, path, body) do
    cond do
      scenario = config[:always] ->
        scenario

      String.ends_with?(path, "/embeddings") ->
        "happy-embeddings"

      String.ends_with?(path, "/completions") and
          not String.ends_with?(path, "/chat/completions") ->
        if match?({:ok, %{"stream" => true}}, Jason.decode(body)),
          do: "happy-completion-stream",
          else: "happy-completion"

      match?({:ok, %{"stream" => true}}, Jason.decode(body)) ->
        "happy-stream"

      true ->
        "happy-json"
    end
  end

  defp respond(conn, "happy-embeddings") do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, @happy_embeddings)
  end

  defp respond(conn, "embeddings-no-usage") do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, @embeddings_no_usage)
  end

  defp respond(conn, "error-429") do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("retry-after", "1")
    |> send_resp(429, @error_429)
  end

  defp respond(conn, "error-503") do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(503, ~s({"error":{"message":"upstream unavailable","type":"server_error"}}))
  end

  defp respond(conn, "happy-completion") do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, @happy_completion)
  end

  defp respond(conn, "happy-completion-stream") do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(@completion_stream_chunks)
  end

  defp respond(conn, "responses-json") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @happy_responses)
  end

  defp respond(conn, "happy-json") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @happy_json)
  end

  # A reasoning model's non-streamed answer: its thinking rides beside the
  # content, in the field DeepSeek and vLLM name `reasoning_content`.
  defp respond(conn, "reasoning-json") do
    body =
      @happy_json
      |> Jason.decode!()
      |> put_in(["choices", Access.at(0), "message", "reasoning_content"], "Let me think.")

    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp respond(conn, "json-partial-usage") do
    body = @happy_json |> Jason.decode!() |> Map.put("usage", %{"completion_tokens" => 9})

    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  defp respond(conn, "happy-cache-write-json") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @happy_cache_write_json)
  end

  defp respond(conn, "happy-stream") do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(@stream_chunks)
  end

  defp respond(conn, "anthropic-content-then-error") do
    chunks = [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg-error","type":"message","role":"assistant","model":"claude-error","content":[],"usage":{"input_tokens":10,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial answer"}}\n\n),
      ~s(event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n)
    ]

    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(chunks)
  end

  defp respond(conn, "anthropic-parallel-tools") do
    chunks = [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg-tools","type":"message","role":"assistant","model":"claude-tools","content":[],"usage":{"input_tokens":10,"output_tokens":0}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"tool-a","name":"get_weather","input":{}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tool-b","name":"get_time","input":{}}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"city\\":"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"zone\\":"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\\"NYC\\"}"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\\"UTC\\"}"}}\n\n),
      ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n),
      ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":9}}\n\n),
      ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
    ]

    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(chunks)
  end

  defp respond(conn, "stream-reasoning") do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    conn =
      Enum.reduce(1..8, conn, fn _n, conn ->
        {:ok, conn} = chunk(conn, @reasoning_chunk)
        # Simulated model think-time between reasoning deltas.
        Process.sleep(40)
        conn
      end)

    stream_chunks(conn, @stream_chunks)
  end

  # Text that keeps flowing for a few seconds: a relay that has started and
  # is nowhere near done, for cutting mid-stream.
  defp respond(conn, "slow-stream") do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    Enum.reduce_while(1..100, conn, fn n, conn ->
      delta =
        ~s(data: {"id":"chatcmpl-stub","object":"chat.completion.chunk","created":0,"model":"llama-3.1-8b","choices":[{"index":0,"delta":{"content":"word#{n} "},"finish_reason":null}]}\n\n)

      # Simulated generation pace between deltas.
      Process.sleep(30)

      case chunk(conn, delta) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
    |> stream_chunks(Enum.drop(@stream_chunks, 2))
  end

  defp respond(conn, "stream-opening-usage") do
    usage = Enum.at(@stream_chunks, -2)
    chunks = [usage | Enum.reject(@stream_chunks, &(&1 == usage))]

    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(chunks)
  end

  defp respond(conn, "stream-no-usage") do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(@stream_chunks_no_usage)
  end

  defp respond(conn, "stream-tools") do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(@stream_chunks_tools)
  end

  defp respond(conn, "json-no-usage") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @json_no_usage)
  end

  defp respond(conn, "json-length") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @json_length)
  end

  defp respond(conn, "deepseek-json") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @deepseek_json)
  end

  defp respond(conn, "error-400-context") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(400, @error_400_context)
  end

  defp respond(conn, "error-401") do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(401, @error_401)
  end

  defp stream_chunks(conn, chunks) do
    Enum.reduce_while(chunks, conn, fn chunk, conn ->
      case chunk(conn, chunk) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  @doc """
  Starts a stub under the test supervisor on an ephemeral port; returns the
  base URL. `opts` are merged into the plug config (`:always`, `:notify`).
  """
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
