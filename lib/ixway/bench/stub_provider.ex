defmodule Ixway.Bench.StubProvider do
  @moduledoc """
  A local stub upstream speaking the Anthropic Messages wire format, served
  by Bandit on an ephemeral port. Scenario selection: a forced `:always`
  mode set at start, else the `x-stub-scenario` request header (which the
  gateway forwards open-list — that is itself part of what's under test),
  else happy-path based on the body's `stream` flag.

  Every hit sends `{:stub_hit, scenario, %{path, headers, body, plan}}` to
  the `:notify` pid so tests can assert on exactly what reached upstream —
  and, in `plan`, on the profile draw the stub answered it under, which is
  how "no profile means no pacing" is checked without timing a stopwatch
  against a loaded box.

  ## Misbehaving on command

  A `:profile` (`Ixway.Bench.Profile`) makes the stub behave like a real
  backend rather than an instant one: a latency distribution before the
  response starts, deadline-scheduled latency between streamed chunks, and
  an injected failure rate. Its scenario wins over every other selector,
  because a failure the caller did not ask for is the point.

      StubProvider.start(always: "bench-stream", profile: Profile.preset(:loaded_local))

  The sleeps are simulated upstream latency, not test synchronization — the
  same carve-out the `hang` scenario has always had. Chunk pacing is
  **deadline-scheduled**: chunk *n* leaves at `start + n × delay`, so the
  cost of writing a chunk does not accumulate into the stream's total the
  way `sleep(delay)`-per-chunk does. A 200-chunk stream at 5ms therefore
  takes ~1s, not "1s plus 200 write costs".
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Bench.Profile
  alias Ixway.Bench.StoredLane

  @happy_sse Enum.join([
               ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg_stub","type":"message","role":"assistant","content":[],"model":"claude-haiku-4-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":472,"cache_creation_input_tokens":0,"cache_read_input_tokens":1800,"output_tokens":2}}}\n\n),
               ~s(event: ping\ndata: {"type": "ping"}\n\n),
               ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
               ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}\n\n),
               ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n),
               ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":89}}\n\n),
               ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
             ])

  # A thinking model's turn: a signed thinking block before the text — what
  # an OpenAI-dialect client behind an Anthropic backend is translated from.
  @thinking_sse Enum.join([
                  ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg_stub","type":"message","role":"assistant","content":[],"model":"claude-haiku-4-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":472,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":2}}}\n\n),
                  ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}\n\n),
                  ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Let me "}}\n\n),
                  ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"think."}}\n\n),
                  ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQBCgIYAhIM"}}\n\n),
                  ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n),
                  ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}\n\n),
                  ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hello"}}\n\n),
                  ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":1}\n\n),
                  ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":89}}\n\n),
                  ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
                ])

  @happy_json ~s({"id":"msg_stub","type":"message","role":"assistant","model":"claude-haiku-4-5","content":[{"type":"text","text":"Hello"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":472,"cache_read_input_tokens":1800,"cache_creation_input_tokens":0,"output_tokens":89}})

  @thinking_json ~s({"id":"msg_stub","type":"message","role":"assistant","model":"claude-haiku-4-5","content":[{"type":"thinking","thinking":"Let me think.","signature":"EqQBCgIYAhIM"},{"type":"text","text":"Hello"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":472,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":89}})

  @error_400 ~s({"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 200000 tokens > 190000 maximum"},"request_id":"req_stub_err"})

  @error_529 ~s({"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}})

  @classifier_judge_json ~s({"id":"msg_bench_judge","type":"message","role":"assistant","model":"claude-bench-judge","content":[{"type":"text","text":"{\\"p_solve\\":0.9,\\"crux\\":\\"deterministic bench forecast\\"}"}],"stop_reason":"end_turn","stop_sequence":null,"usage":{"input_tokens":100,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":20}})

  # Shape copied from a real Ollama 0.32.5 reply to a model it does not have.
  @error_404 ~s({"type":"error","error":{"type":"not_found_error","message":"model 'absent-model' not found"},"request_id":"req_stub_404"})

  @mid_stream_error Enum.join([
                      ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg_stub","type":"message","role":"assistant","content":[],"model":"claude-haiku-4-5","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":472,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1}}}\n\n),
                      ~s(event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n)
                    ])

  @doc "The exact happy-path SSE bytes, for byte-fidelity assertions."
  @spec happy_sse() :: binary()
  def happy_sse, do: @happy_sse

  @doc "The exact 400 error bytes (contains the load-bearing wording)."
  @spec error_400() :: binary()
  def error_400, do: @error_400

  @doc "The exact 404 model-not-found bytes."
  @spec error_404() :: binary()
  def error_404, do: @error_404

  @doc "The exact mid-stream-error SSE bytes."
  @spec mid_stream_error() :: binary()
  def mid_stream_error, do: @mid_stream_error

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, config) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)
    plan = Profile.plan(config[:profile])
    scenario = plan.failure || scenario(conn, config, body)

    if scenario == "classifier-judge" do
      if counter = config[:judge_counter], do: :counters.add(counter, 1, 1)
      delay = config[:judge_delay_ms] || 0
      if delay > 0, do: Process.sleep(delay)
    end

    if pid = config[:notify] do
      send(
        pid,
        {:stub_hit, scenario,
         %{
           path: conn.request_path,
           query: conn.query_string,
           headers: conn.req_headers,
           body: body,
           plan: plan
         }}
      )
    end

    # Simulated upstream think-time, not test synchronization (see the
    # moduledoc, and the long-standing `hang` scenario carve-out).
    if plan.delay_ms > 0, do: Process.sleep(plan.delay_ms)

    conn
    |> put_private(:stub_chunk_delay_ms, plan.chunk_delay_ms)
    |> respond(scenario, body)
  end

  defp scenario(conn, config, body) do
    forced = config[:always]
    header = conn |> get_req_header("x-stub-scenario") |> List.first()

    cond do
      classifier_judge?(body, config[:judge_model]) ->
        "classifier-judge"

      forced == "bench-stream" and conn.request_path == "/v1/responses" ->
        "bench-responses-stream"

      forced ->
        forced

      header ->
        header

      true ->
        case Jason.decode(body) do
          {:ok, %{"stream" => true}} -> "happy-stream"
          _ -> "happy-json"
        end
    end
  end

  defp classifier_judge?(body, model) when is_binary(model) do
    needle = Jason.encode!(model)

    (:binary.match(body, ~s("model":#{needle})) != :nomatch or
       :binary.match(body, ~s("model": #{needle})) != :nomatch) and
      match?({:ok, %{"model" => ^model}}, Jason.decode(body))
  end

  defp classifier_judge?(_body, _model), do: false

  defp respond(conn, "happy-stream", _body) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("request-id", "req_stub_123")
    |> put_resp_header("anthropic-ratelimit-requests-remaining", "99")
    |> send_chunked(200)
    |> stream_chunks(String.split(@happy_sse, "\n\n", trim: true) |> Enum.map(&(&1 <> "\n\n")))
  end

  defp respond(conn, "thinking-stream", _body) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(String.split(@thinking_sse, "\n\n", trim: true) |> Enum.map(&(&1 <> "\n\n")))
  end

  defp respond(conn, "thinking-json", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, @thinking_json)
  end

  defp respond(conn, "happy-json", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("request-id", "req_stub_123")
    |> send_resp(200, @happy_json)
  end

  # A non-streamed body that reaches the gateway as two frames, as a real
  # upstream's large JSON reply does. A relay that stops reading at the first
  # failed client write holds half a document and no usage.
  defp respond(conn, "happy-json-split", _body) do
    split = div(byte_size(@happy_json), 2)

    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("request-id", "req_stub_123")
    |> send_chunked(200)
    |> write_chunks([binary_part(@happy_json, 0, split)])
    |> tap(fn _ -> Process.sleep(20) end)
    |> write_chunks([binary_part(@happy_json, split, byte_size(@happy_json) - split)])
  end

  defp respond(conn, "classifier-judge", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("request-id", "req_bench_judge")
    |> send_resp(200, @classifier_judge_json)
  end

  defp respond(conn, "error-400", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("request-id", "req_stub_err")
    |> send_resp(400, @error_400)
  end

  defp respond(conn, "error-404", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> put_resp_header("request-id", "req_stub_404")
    |> send_resp(404, @error_404)
  end

  defp respond(conn, "error-529", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(529, @error_529)
  end

  defp respond(conn, "mid-stream-error", _body) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("request-id", "req_stub_stream_error")
    |> send_chunked(200)
    |> stream_chunks(
      String.split(@mid_stream_error, "\n\n", trim: true)
      |> Enum.map(&(&1 <> "\n\n"))
    )
  end

  # Test stub echoing the received request back as JSON under an explicit
  # application/json content-type — not user-facing HTML.
  # sobelow_skip ["XSS.SendResp"]
  defp respond(conn, "echo", body) do
    payload =
      Jason.encode!(%{
        "received_body" => Base.encode64(body),
        "headers" => Map.new(conn.req_headers),
        "path" => conn.request_path,
        "query" => conn.query_string
      })

    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, payload)
  end

  # Many small frames so per-chunk relay overhead is measurable
  # (mix bench.overhead divides the duration delta by the chunk count).
  defp respond(conn, "bench-stream", _body) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(bench_stream_chunks())
  end

  defp respond(conn, "bench-responses-stream", _body) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> send_chunked(200)
    |> stream_chunks(StoredLane.chunks())
  end

  # Ollama's queue-overflow response — its only saturation signal, since it
  # exposes no /metrics at all.
  defp respond(conn, "ollama-busy", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(
      503,
      ~s({"error":"server busy, please try again. maximum pending requests exceeded"})
    )
  end

  defp respond(conn, "count-tokens", _body) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(200, ~s({"input_tokens": 2095}))
  end

  # Holds the connection open without sending a byte — a slow upstream, for
  # exercising egress pool exhaustion. The sleep simulates upstream latency
  # (it is not test synchronization); callers finish long before it fires.
  defp respond(conn, "hang", _body) do
    Process.sleep(60_000)
    send_resp(conn, 204, "")
  end

  @doc """
  The exact chunk writes of the `bench-stream` scenario.

  `mix bench.overhead` divides the paths' duration delta by this list's
  length, so the denominator and the stream come from one definition — a
  hand-maintained count drifted from the real stream (204 against 202 actual
  writes) without anything noticing.
  """
  @spec bench_stream_chunks() :: [String.t()]
  def bench_stream_chunks do
    head =
      ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"msg_bench","type":"message","role":"assistant","content":[],"model":"claude-bench","stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":100,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1}}}\n\n) <>
        ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n)

    deltas =
      for i <- 1..200 do
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"chunk #{i} "}}\n\n)
      end

    tail =
      ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n) <>
        ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":200}}\n\n) <>
        ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)

    [head] ++ deltas ++ [tail]
  end

  defp stream_chunks(conn, chunks) do
    case conn.private[:stub_chunk_delay_ms] do
      nil -> write_chunks(conn, chunks)
      0 -> write_chunks(conn, chunks)
      delay_ms -> write_chunks_paced(conn, chunks, delay_ms)
    end
  end

  defp write_chunks(conn, chunks) do
    Enum.reduce_while(chunks, conn, fn chunk, conn ->
      case chunk(conn, chunk) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  # Deadline-scheduled, not sleep-per-chunk: chunk n is due at
  # `start + n × delay`, so the cost of writing a chunk is absorbed by the
  # next chunk's slack instead of accumulating into the stream's duration.
  # Sleeping `delay` after each write makes a 200-chunk stream measurably
  # longer than `200 × delay` and makes the pacing itself a variable in a
  # latency measurement, which is the opposite of what a bench backend is
  # for.
  defp write_chunks_paced(conn, chunks, delay_ms) do
    started = System.monotonic_time(:millisecond)

    chunks
    |> Enum.with_index(1)
    |> Enum.reduce_while(conn, fn {chunk_data, nth}, conn ->
      case pacing_wait_ms(started, System.monotonic_time(:millisecond), nth, delay_ms) do
        0 -> :ok
        wait_ms -> Process.sleep(wait_ms)
      end

      case chunk(conn, chunk_data) do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  @doc """
  How long to wait before chunk `nth` goes out: the gap to that chunk's
  **absolute** deadline, `started_ms + nth * delay_ms`, clamped at zero.

  Public because it is the definition the pacing test asserts against, the
  way `Profile.quantile/2` is public for the distribution test. The entire
  difference between deadline scheduling and sleeping `delay_ms` after every
  write lives in this one expression: time already spent writing is slack
  the next chunk gives back rather than duration the stream accumulates, and
  a stream whose writes outrun its schedule stops sleeping instead of
  falling further behind. Wall-clock cannot show that — the two strategies
  differ by the per-chunk write cost, which is tens of microseconds against
  a millisecond interval — so the test drives this function on a simulated
  clock instead.
  """
  @spec pacing_wait_ms(
          started_ms :: integer(),
          now_ms :: integer(),
          nth :: pos_integer(),
          delay_ms :: pos_integer()
        ) :: non_neg_integer()
  def pacing_wait_ms(started_ms, now_ms, nth, delay_ms) do
    max(started_ms + nth * delay_ms - now_ms, 0)
  end

  @doc """
  Starts a stub under the test supervisor on an ephemeral port; returns the
  base URL. `opts` are merged into the plug config (`:always`, `:notify`,
  `:profile`), except `:shutdown_timeout`, which passes through to Bandit —
  tests using the `hang` scenario set it low so teardown does not wait out
  the default 15s drain for a handler that is deliberately mid-sleep.
  """
  @spec start(keyword()) :: String.t()
  def start(opts \\ []) do
    {shutdown_opts, plug_opts} = Keyword.split(opts, [:shutdown_timeout])

    bandit_opts =
      case shutdown_opts do
        [] -> []
        _set -> [thousand_island_options: shutdown_opts]
      end

    pid =
      ExUnit.Callbacks.start_supervised!(
        {Bandit,
         [plug: {__MODULE__, plug_opts}, scheme: :http, ip: :loopback, port: 0] ++ bandit_opts},
        id: make_ref()
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end
end
