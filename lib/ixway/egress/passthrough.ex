defmodule Ixway.Egress.Passthrough do
  @moduledoc """
  Raw relay for dialect-matched requests.

  Bytes in, bytes out: response chunks are relayed exactly as received while
  a copy accumulates for the observation plane, with per-chunk
  `[byte_offset, ms]` timings. Success responses stream to the client as
  they arrive. By default the transport buffers error statuses (>= 400) so
  the caller can fail over pre-first-byte or relay them byte-exact. The
  Claude subscription relay sends error responses as they arrive, with the
  upstream status and no speculative keepalive. Its transport keeps the
  native bearer out of Finch request telemetry.

  Client disconnects surface as `{:error, :closed}` from `Plug.Conn.chunk/2`
  — Bandit cannot eagerly kill the handler — and halt the upstream
  stream via the reader's halt signal so nobody pays for
  tokens no one is reading. That holds for a *streamed* request only: a
  non-streamed upstream finished generating before its first byte, so
  halting saves nothing and leaves settlement half a JSON document with no
  usage in it — the relay reads the rest instead (`:drain`). During zero-byte windows (non-streaming
  requests, long TTFT) an abort stays invisible: probing was
  investigated and deliberately not built — Bandit 1.x exposes no supported
  liveness signal, `:inet.peername/1` still succeeds after a peer FIN, and
  reading or flipping the socket active from under Bandit's passive-mode
  ownership can eat pipelined request bytes. Revisit if Bandit grows a
  liveness API.

  The upstream read runs in an `Ixway.Egress.Pump`, so this process — the
  only one that may write to the client — can wake while the upstream is
  silent. One frame is in flight at a time, so backpressure is unchanged. It
  wakes for two reasons. A streamed request whose upstream is silent gets SSE
  comment keepalives (`Ixway.Egress.Keepalive`, ADR-0175). And a stopping
  node's drain can cut it at its deadline (ADR-0196): a relay that has
  started ends at the next event boundary with the dialect's in-band
  `overloaded_error`, and one that has not answers `:gateway_draining`, which
  the gateway turns into a retryable refusal rather than a failover.

  Per-chunk `[byte_offset, ms]` timings are only collected while the global
  raw-capture switch is on: their sole runtime consumer is the
  `raw_captures` insert, and with capture off the lists were deep-copied
  through every process hop just to be dropped. The switch is
  read once per request, not per chunk.
  """

  @behaviour Ixway.Egress

  alias Ixway.Egress.{ClaudeSubscriptionTransport, HopHeaders, Keepalive}
  alias Ixway.Egress.{ProviderFailure, Pump, Request, Result, StreamEnd}
  alias Ixway.Metrics
  alias Ixway.Operator.Settings

  @hop_by_hop ~w(connection keep-alive proxy-authenticate proxy-authorization te trailer
                 transfer-encoding upgrade)

  # Relayed bytes are served from the gateway's own origin. An upstream (or a
  # compromised/misconfigured one) must not be able to set cookies, loosen
  # CORS or install a CSP for that origin, so these never cross the relay.
  # Computed at compile time; the per-header check stays a set lookup.
  # `clear-site-data`, `refresh`, `strict-transport-security` and `alt-svc`
  # act on the gateway's origin too (wiping its storage, redirecting the
  # browser, pinning HTTPS or redirecting its transport), never on the
  # provider's, so they are dropped as well.
  @origin_scoped_headers ~w(set-cookie set-cookie2 content-security-policy
                            content-security-policy-report-only
                            x-content-type-options clear-site-data refresh
                            strict-transport-security alt-svc)

  # A relayed body is never a page: if a buffered relay carries text/html it
  # must not run script or load anything on the dashboard origin. The upstream
  # CSP is dropped, so this fixed policy replaces it.
  @relay_csp "default-src 'none'; sandbox"

  @impl true
  def execute(%Request{} = request, conn) do
    keepalive_ms = Keepalive.interval_for(request.stream, request.ingress_dialect)
    execute(request, conn, transport_options(keepalive_ms))
  end

  @doc "Relay the subscription response status and bytes without a pre-response keepalive."
  @spec execute_faithful(Request.t(), Plug.Conn.t()) ::
          {:ok, Plug.Conn.t(), Result.t()} | {:error, Plug.Conn.t(), term()}
  def execute_faithful(%Request{} = request, conn) do
    relay(request, conn, transport_options(nil), :faithful_pending)
  end

  defp transport_options(keepalive_ms) do
    pool = Application.get_env(:ixway, :egress_pool, [])

    %{
      pool: Keyword.get(pool, :finch, Ixway.Finch),
      checkout_ms: Settings.value!("egress.pool_timeout_ms"),
      copy_limit: copy_limit(),
      timings: collect_timings?(),
      keepalive_ms: keepalive_ms,
      delivery_check: nil
    }
  end

  @doc "Relay under explicit boot transport limits and current delivery authority."
  @spec execute(Request.t(), Plug.Conn.t(), map()) ::
          {:ok | :upstream_error, Plug.Conn.t(), Result.t()} | {:error, Plug.Conn.t(), term()}
  def execute(%Request{} = request, conn, transport) do
    # An earlier attempt's keepalive may already have committed this
    # response; its status line is on the wire and only frames may follow.
    mode = if Keepalive.committed_dialect(conn), do: :committed, else: :pending
    relay(request, conn, transport, mode)
  end

  defp relay(request, conn, transport, mode) do
    started_at = DateTime.utc_now()
    started_mono = System.monotonic_time(:millisecond)

    acc = %{
      conn: conn,
      status: nil,
      headers: [],
      mode: mode,
      copy: [],
      copy_limit: transport.copy_limit,
      copy_truncated: false,
      bytes: 0,
      timings: [],
      timing_count: 0,
      collect_timings?: transport.timings,
      first_byte_at: nil,
      started_mono: started_mono,
      stream?: request.stream == true,
      inspect_refusal?: request.safety_fallback and not request.stream,
      keepalive_ms: transport.keepalive_ms,
      delivery_check: transport.delivery_check,
      dialect: request.ingress_dialect,
      last_write_us: System.monotonic_time(:microsecond),
      at_boundary?: true,
      # A drain's cut, waiting for the relay to reach an event boundary.
      cut: nil,
      gateway_cut: false,
      client_closed: false,
      relay_us: 0,
      relay_chunks: 0
    }

    # `receive_timeout` is the per-chunk idle guard, deliberately NOT passed
    # as Finch's `request_timeout` — that one is a total wall-clock deadline
    # and would kill healthy long generations (a slow local model streaming
    # for eleven minutes is working, not stuck).
    case read(request, acc, transport) do
      {:ok, acc} ->
        acc |> flatten_copy() |> say_if_cut(request) |> settle(started_at)

      {:error, exception, acc} ->
        acc = acc |> flatten_copy() |> say_if_cut(request)
        settle_error(exception, acc, started_at)
    end
  end

  defp read(request, %{mode: :faithful_pending} = acc, %{checkout_ms: checkout_ms}) do
    pump = Pump.start(&ClaudeSubscriptionTransport.stream(request, checkout_ms, &1))
    pump_loop(pump, acc)
  end

  defp read(request, acc, transport) do
    finch_request =
      Finch.build(method_atom(request.method), request.url, request.headers, request.body)

    receive_timeout = request.receive_timeout

    pump =
      Pump.start(fn emit ->
        stream(finch_request, nil, receive_timeout, transport, fn frame, nil ->
          {emit.(frame), nil}
        end)
      end)

    pump_loop(pump, acc)
  end

  defp pump_loop(pump, acc) do
    case next_frame(pump, acc, wait_ms(acc)) do
      {:item, frame} -> on_frame(pump, handle_frame(frame, acc))
      {:done, result} -> pumped(result, acc)
      {:cut, reason} -> cut(pump, %{acc | cut: reason})
      :timeout -> on_timeout(pump, acc)
    end
  end

  defp next_frame(pump, %{delivery_check: nil}, wait), do: Pump.next(pump, wait)

  defp next_frame(pump, %{delivery_check: check} = acc, wait) do
    # Recheck after waking and before handing any upstream bytes to the socket owner.
    # Also wake during upstream silence when ordinary SSE keepalives are disabled.
    event = Pump.next(pump, min(wait, 250))

    cond do
      check.() != :ok -> {:cut, :authority_revoked}
      event == :timeout and wait > 250 -> next_frame(pump, acc, wait_ms(acc))
      true -> event
    end
  end

  # A cut waiting for an event boundary has reached one.
  defp on_frame(pump, {:cont, %{cut: reason, at_boundary?: true} = acc}) when reason != nil do
    Pump.stop(pump)
    {:ok, end_relay(acc, :restart_frame)}
  end

  defp on_frame(pump, {:cont, acc}) do
    Pump.ack(pump, :cont)
    pump_loop(pump, acc)
  end

  defp on_frame(pump, {:halt, acc}) do
    Pump.ack(pump, :halt)
    pumped(Pump.await_done(pump), acc)
  end

  # The relay did not reach an event boundary within the cut's grace: no
  # frame can be written without splitting an upstream event.
  defp on_timeout(pump, %{cut: reason} = acc) when reason != nil do
    Pump.stop(pump)
    {:ok, end_relay(acc, :no_frame)}
  end

  defp on_timeout(pump, acc) do
    case keepalive(acc) do
      {:ok, acc} ->
        pump_loop(pump, acc)

      # Nobody is reading. Killing the read closes the upstream connection,
      # which is what stops the generation.
      {:closed, acc} ->
        Pump.stop(pump)
        {:ok, %{acc | client_closed: true}}
    end
  end

  # A drain's cut (ADR-0196). Nothing relayed yet: the gateway answers a
  # retryable refusal — in-band if a keepalive committed the response — and
  # does not fail over. A relay between upstream events ends now; one in the
  # middle of an event waits for its end (`wait_ms/1`). A drain whose client is
  # already gone just stops.
  defp cut(pump, %{mode: mode} = acc)
       when mode in [:pending, :faithful_pending, :committed, :buffer] do
    Pump.stop(pump)
    count_cut(acc, :pending)
    {:error, StreamEnd.cancellation_reason(acc.cut), acc}
  end

  defp cut(pump, %{mode: :drain} = acc) do
    Pump.stop(pump)
    {:ok, acc}
  end

  defp cut(pump, %{mode: :relay, cut: :authority_revoked} = acc) do
    Pump.stop(pump)
    {:ok, end_relay(acc, if(acc.at_boundary?, do: :restart_frame, else: :no_frame))}
  end

  defp cut(pump, %{mode: :relay, at_boundary?: true} = acc) do
    Pump.stop(pump)
    {:ok, end_relay(acc, :restart_frame)}
  end

  defp cut(pump, acc), do: pump_loop(pump, acc)

  defp end_relay(acc, frame) do
    count_cut(acc, :relay)
    acc = %{acc | gateway_cut: true}

    if frame == :restart_frame and sse_relay?(acc) do
      case Plug.Conn.chunk(acc.conn, StreamEnd.cancellation_frame(acc.dialect, acc.cut)) do
        {:ok, conn} -> %{acc | conn: conn}
        {:error, _reason} -> %{acc | client_closed: true}
      end
    else
      acc
    end
  end

  defp sse_relay?(acc), do: acc.stream? and is_atom(acc.dialect) and event_stream?(acc.headers)

  defp count_cut(acc, phase) do
    if acc.cut in [:authority_revoked, :request_deadline, :authority_unavailable],
      do:
        :telemetry.execute([:ixway, :managed_authority, :cut], %{count: 1}, %{
          path: :passthrough,
          reason: acc.cut,
          phase: phase
        }),
      else: Metrics.inc("ixway_gateway_drain_cuts_total", egress_path: :passthrough, phase: phase)

    acc
  end

  # The longest this process waits on the upstream before it wakes on its own:
  # for the next keepalive, or — with a cut waiting for an event boundary —
  # for the cut's grace.
  @cut_grace_ms 1_000

  defp wait_ms(%{cut: reason}) when reason != nil, do: @cut_grace_ms
  defp wait_ms(%{keepalive_ms: nil}), do: :infinity
  defp wait_ms(acc), do: until_keepalive(acc)

  # The producer read with no accumulator of its own; this one is the relay's.
  defp pumped({:ok, nil}, acc), do: {:ok, acc}
  defp pumped({:error, exception, nil}, acc), do: {:error, exception, acc}
  defp pumped({:error, exception}, acc), do: {:error, exception, acc}

  defp until_keepalive(acc) do
    since_ms = div(System.monotonic_time(:microsecond) - acc.last_write_us, 1000)
    max(acc.keepalive_ms - since_ms, 0)
  end

  # The first keepalive commits the 200; later ones only keep the line warm.
  # A relay mid-way through an upstream event cannot take a comment without
  # splitting that event, and a buffered error or a drain has no client
  # stream to keep alive, so those only restart the clock.
  defp keepalive(%{mode: :pending} = acc) do
    {outcome, conn} = Keepalive.commit(acc.conn, acc.dialect)
    Keepalive.count(outcome, acc.dialect, :passthrough, :commit)
    {outcome, %{acc | conn: conn, mode: :committed, last_write_us: now_us()}}
  end

  defp keepalive(%{mode: mode, at_boundary?: true} = acc) when mode in [:committed, :relay] do
    {outcome, conn} = Keepalive.beat(acc.conn)
    Keepalive.count(outcome, acc.dialect, :passthrough, :silence)
    {outcome, %{acc | conn: conn, last_write_us: now_us()}}
  end

  defp keepalive(acc), do: {:ok, %{acc | last_write_us: now_us()}}

  defp now_us, do: System.monotonic_time(:microsecond)

  # The copy becomes one binary here rather than in `build_result/2`, so the
  # end-of-stream check below and settlement read the same bytes once.
  defp flatten_copy(acc), do: %{acc | copy: IO.iodata_to_binary(acc.copy)}

  # A streamed relay that reached the client and then ended without the
  # dialect's terminal frame — the upstream dropped the connection, or closed
  # it cleanly early — gets the in-band error the translated path writes for
  # the same event, so the client can tell a cut stream from an empty answer
  # (ADR-0173). Decided once, at the end, from the copy settlement
  # reads anyway; never per chunk. The frame is written to the client only:
  # the copy stays the upstream's bytes, so settlement prices the stream as
  # it always has. A capped copy may simply not hold the terminator, so it is
  # left alone, as settlement leaves it.
  defp say_if_cut(acc, request) do
    if cut?(acc, request) do
      error = StreamEnd.cut_frame(request.ingress_dialect, StreamEnd.cut_message())
      frame = if acc.at_boundary?, do: error, else: ["\n\n", error]

      case Plug.Conn.chunk(acc.conn, frame) do
        {:ok, conn} -> %{acc | conn: conn}
        {:error, _reason} -> %{acc | client_closed: true}
      end
    else
      acc
    end
  end

  defp cut?(
         %{
           mode: :relay,
           client_closed: false,
           copy_truncated: false,
           gateway_cut: false,
           copy: body
         } = acc,
         %Request{stream: true, ingress_dialect: dialect}
       )
       when is_atom(dialect) and not is_nil(dialect) and is_binary(body) do
    event_stream?(acc.headers) and not StreamEnd.terminated?(dialect, body) and
      not StreamEnd.error_event?(dialect, body)
  end

  defp cut?(_acc, _request), do: false

  defp event_stream?(headers) do
    case header_value(headers, "content-type") do
      value when is_binary(value) ->
        String.starts_with?(String.downcase(value), "text/event-stream")

      _ ->
        false
    end
  end

  # Finch raises (rather than returning) when a pool checkout times out, and
  # exits on some transport failures. Unhandled, that bypasses the caller's
  # failover, cooldown, dialect error envelope, and — worst — the settlement
  # record, so a saturated node would serve 500s that no ledger ever sees.
  # Checkout timeouts are classified as `{:pool_saturated, _}` so the caller
  # sheds instead of cooling a backend that was never reached;
  # `pool_timeout` is deliberately short so saturation surfaces in about a
  # second rather than stalling the client for Finch's default 5s.
  defp stream(finch_request, acc, receive_timeout, transport, on_frame) do
    Finch.stream_while(
      finch_request,
      transport.pool,
      acc,
      on_frame,
      receive_timeout: receive_timeout,
      pool_timeout: transport.checkout_ms
    )
  rescue
    exception -> {:error, Ixway.Egress.classify_transport_error(exception)}
  catch
    :exit, reason -> {:error, Ixway.Egress.classify_transport_error({:exit, reason})}
  end

  defp handle_frame({:status, status}, acc), do: {:cont, %{acc | status: status}}

  defp handle_frame({:headers, headers}, %{mode: :pending} = acc) do
    acc = %{acc | headers: acc.headers ++ headers}

    if acc.status >= 400 or acc.inspect_refusal? do
      # Buffered: the caller decides between failover and byte-exact relay.
      {:cont, %{acc | mode: :buffer}}
    else
      start_relay(acc)
    end
  end

  defp handle_frame({:headers, headers}, %{mode: :faithful_pending} = acc) do
    headers = HopHeaders.strip_connection_fields(headers)

    headers =
      if acc.status in 300..399 do
        # Forward the redirect status and body without directing the client
        # to replay its subscription credential at a different location.
        Enum.reject(headers, fn {name, _value} -> String.downcase(name) == "location" end)
      else
        headers
      end

    start_relay(%{acc | headers: acc.headers ++ headers})
  end

  # A keepalive already sent the status line. An upstream error is buffered
  # exactly as before — the caller may still fail over, and otherwise writes
  # it in-band — and a success relays its frames under the committed 200.
  defp handle_frame({:headers, headers}, %{mode: :committed} = acc) do
    acc = %{acc | headers: acc.headers ++ headers}
    {:cont, %{acc | mode: if(acc.status >= 400, do: :buffer, else: :relay)}}
  end

  defp handle_frame({:headers, trailers}, acc),
    do: {:cont, %{acc | headers: acc.headers ++ trailers}}

  # The client went away mid-relay; keep the copy, write nothing more.
  defp handle_frame({:data, data}, %{mode: :drain} = acc), do: {:cont, record_chunk(acc, data)}

  defp handle_frame({:data, data}, %{mode: :buffer} = acc) do
    if acc.status < 400 and acc.bytes + byte_size(data) > acc.copy_limit do
      started_us = System.monotonic_time(:microsecond)
      # Inspection is bounded. Beyond the cap, resume the byte-exact relay,
      # including every buffered byte, and forgo refusal fallback.
      conn = acc.conn |> copy_response_headers(acc.headers) |> Plug.Conn.send_chunked(acc.status)
      buffered = acc.copy
      acc = %{record_chunk(acc, data) | conn: conn, mode: :relay}

      case Plug.Conn.chunk(conn, [buffered, data]) do
        {:ok, conn} ->
          {:cont,
           %{
             acc
             | conn: conn,
               relay_us: acc.relay_us + System.monotonic_time(:microsecond) - started_us,
               relay_chunks: acc.relay_chunks + 1
           }}

        {:error, _reason} ->
          client_gone(acc)
      end
    else
      {:cont, record_chunk(acc, data)}
    end
  end

  # The two monotonic reads bracketing this clause are ADR-0014's metric 2
  # measured in production rather than only on the bench: everything the
  # gateway does with one upstream chunk, from Finch handing it over to the
  # socket write returning. ~50ns per chunk against a per-chunk relay cost
  # measured in single-digit microseconds, and the ratchet's
  # `per_chunk_added_p50_ms` is the guard that it stays that way.
  #
  # What it includes, and cannot exclude: client backpressure. `chunk/2` is
  # synchronous to the client socket on purpose — that is what gives
  # the relay end-to-end backpressure — so a slow reader inflates this
  # number. Named for what it is, in `Ixway.Metrics` and on the methodology
  # page, rather than quietly reported as pure gateway cost.
  defp handle_frame({:data, data}, %{mode: :relay} = acc) do
    started_us = System.monotonic_time(:microsecond)
    acc = record_chunk(acc, data)

    case Plug.Conn.chunk(acc.conn, data) do
      {:ok, conn} ->
        {:cont,
         %{
           acc
           | conn: conn,
             relay_us: acc.relay_us + (System.monotonic_time(:microsecond) - started_us),
             relay_chunks: acc.relay_chunks + 1,
             last_write_us: started_us,
             at_boundary?: event_boundary?(data)
         }}

      {:error, _reason} ->
        client_gone(acc)
    end
  end

  defp handle_frame({:trailers, trailers}, acc),
    do: {:cont, %{acc | headers: acc.headers ++ trailers}}

  defp start_relay(acc) do
    conn =
      acc.conn
      |> copy_response_headers(acc.headers)
      |> Plug.Conn.send_chunked(acc.status)

    {:cont, %{acc | conn: conn, mode: :relay}}
  end

  # A comment or a cut's frame may follow these bytes only if they end an SSE
  # event.
  defp event_boundary?(data) do
    String.ends_with?(data, "\n\n") or String.ends_with?(data, "\r\n\r\n")
  end

  # Halting a streamed relay is what stops the provider generating tokens
  # nobody will read. A non-streamed upstream already generated all of them
  # before its first byte, and the usage block is in its last bytes: an edge
  # timeout on a long non-streamed answer used to settle it with no usage.
  defp client_gone(%{stream?: true} = acc), do: {:halt, %{acc | client_closed: true}}
  defp client_gone(acc), do: {:cont, %{acc | client_closed: true, mode: :drain}}

  # The relay is never capped — bytes always reach the client. What is capped
  # is the copy retained for settlement: without a bound, a misbehaving or
  # non-LLM upstream inflates one request's memory arbitrarily, and the
  # config's promise that capture is not a memory-amplification vector was
  # enforced one stage too late. Timing entries are bounded by
  # count for the same reason — tiny chunks could grow the list unboundedly
  # below the byte cap.
  @max_timing_entries 50_000

  defp record_chunk(acc, data) do
    over_cap = acc.bytes + byte_size(data) > acc.copy_limit

    if over_cap and not acc.copy_truncated do
      :telemetry.execute([:ixway, :egress, :copy_truncated], %{bytes: acc.bytes}, %{})
    end

    %{
      acc
      | # `[acc.copy, data]` rather than `[acc.copy | data]`: both are valid
        # iodata, but the improper form reads to Dialyzer as an accidental cons
        # onto a binary. One extra cons cell per chunk, no copying either way.
        copy: if(over_cap, do: acc.copy, else: [acc.copy, data]),
        copy_truncated: acc.copy_truncated or over_cap,
        bytes: acc.bytes + byte_size(data),
        timings: push_timing(acc),
        timing_count: acc.timing_count + 1,
        first_byte_at: acc.first_byte_at || DateTime.utc_now()
    }
  end

  # Timings are dead weight when raw capture is off.
  defp push_timing(%{collect_timings?: false} = acc), do: acc.timings

  defp push_timing(%{timing_count: count} = acc) when count < @max_timing_entries do
    [[acc.bytes, System.monotonic_time(:millisecond) - acc.started_mono] | acc.timings]
  end

  defp push_timing(acc), do: acc.timings

  defp copy_limit do
    Settings.value!("gateway.max_settlement_copy_bytes")
  end

  # The global raw-capture switch (`config :ixway, Ixway.Gateway,
  # raw_capture:`), read once per request: `raw_captures` inserts are the
  # only runtime consumer of chunk timings, so with capture off nothing can
  # ever read them. The per-key half of the capture decision is
  # deliberately ignored here — the hot path should not depend on key shape,
  # and collecting for a key that opted out only costs that request its list.
  defp collect_timings? do
    Settings.value!("gateway.raw_capture")
  end

  defp settle(acc, started_at) do
    result = build_result(acc, started_at)

    cond do
      acc.mode == :buffer and acc.status >= 400 ->
        {:upstream_error, acc.conn, result}

      acc.mode == :buffer and ProviderFailure.safety_refusal?(result.body) ->
        {:upstream_error, acc.conn, %{result | error: :safety_refusal}}

      acc.mode == :buffer ->
        relay_inspected(acc, result)

      true ->
        {:ok, acc.conn, %{result | relayed: true}}
    end
  end

  # Preserve the passthrough's chunked relay, including disconnect accounting,
  # after inspection. The inspection copy never limits what reaches the client.
  defp relay_inspected(acc, result) do
    started = System.monotonic_time(:microsecond)
    conn = acc.conn |> copy_response_headers(acc.headers) |> Plug.Conn.send_chunked(acc.status)

    case Plug.Conn.chunk(conn, result.body) do
      {:ok, conn} ->
        relay = %{us: System.monotonic_time(:microsecond) - started, chunks: 1}
        {:ok, conn, %{result | relayed: true, relay: relay}}

      {:error, _} ->
        {:ok, conn, %{result | relayed: true, client_closed: true}}
    end
  end

  # Mid-stream upstream failure after relay started: nothing recoverable —
  # report as ok-with-interruption so the caller records it; the client sees
  # a truncated response, which is exactly what happened. `upstream_dropped`
  # is what lets the caller mark it interrupted even for a non-streaming
  # body, where there is no message_stop sentinel to notice its absence.
  defp settle_error(exception, acc, started_at) do
    case acc.mode do
      mode when mode in [:relay, :drain] ->
        result = build_result(acc, started_at)

        {:ok, acc.conn,
         %{
           result
           | relayed: true,
             client_closed: acc.client_closed,
             upstream_dropped: not acc.client_closed,
             error: exception
         }}

      # Nothing relayed. `acc.conn` is the caller's conn unless a keepalive
      # committed it, and then it is the only conn that knows so.
      _ ->
        {:error, acc.conn, exception}
    end
  end

  defp build_result(acc, started_at) do
    %Result{
      http_status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(acc.copy),
      chunk_timings: Enum.reverse(acc.timings),
      upstream_started_at: started_at,
      first_byte_at: acc.first_byte_at,
      completed_at: DateTime.utc_now(),
      upstream_request_id: upstream_request_id(acc.headers),
      client_closed: acc.client_closed,
      gateway_cut: acc.gateway_cut,
      gateway_cut_reason: if(acc.gateway_cut, do: StreamEnd.cancellation_reason(acc.cut)),
      copy_truncated: acc.copy_truncated,
      relay: %{us: acc.relay_us, chunks: acc.relay_chunks},
      origin: :upstream
    }
  end

  @doc """
  The provider's request id from its response headers: Anthropic's
  `request-id`, else the OpenAI-style `x-request-id` most OpenAI-compatible
  servers send. Not proof the provider minted it — some servers echo a
  client's own `x-request-id` — so settlement drops an echo and the value
  stays outside the hash chain (ADR-0295).
  """
  @spec upstream_request_id([{String.t(), String.t()}]) :: String.t() | nil
  def upstream_request_id(headers) do
    header_value(headers, "request-id") || header_value(headers, "x-request-id")
  end

  defp method_atom("POST"), do: :post
  defp method_atom("GET"), do: :get
  defp method_atom("HEAD"), do: :head
  defp method_atom("PUT"), do: :put
  defp method_atom("DELETE"), do: :delete

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == name, do: value
    end)
  end

  @doc """
  Copies upstream response headers onto the conn, dropping hop-by-hop and
  length/encoding headers (the relay re-frames the body as chunked; bodies
  are plaintext because we force `accept-encoding: identity` upstream).

  Cookie, CORS (`access-control-*`), CSP, `clear-site-data`, `refresh`,
  `strict-transport-security` and `alt-svc` headers are also dropped, because
  the relayed response is served from the gateway's own origin. Every response
  that passes through here carries `x-content-type-options: nosniff` and the
  fixed `content-security-policy: default-src 'none'; sandbox`. A stream the
  keepalive already committed has sent its headers before any upstream header
  exists; `Ixway.Egress.Keepalive.commit/2` sets the same two itself.
  """
  @spec copy_response_headers(Plug.Conn.t(), [{String.t(), String.t()}]) :: Plug.Conn.t()
  def copy_response_headers(conn, headers) do
    headers
    |> Enum.reduce(conn, &copy_response_header/2)
    |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
    |> Plug.Conn.put_resp_header("content-security-policy", @relay_csp)
  end

  defp copy_response_header({name, value}, conn) do
    lower = String.downcase(name)

    cond do
      lower in @hop_by_hop or lower == "content-length" -> conn
      lower in @origin_scoped_headers or String.starts_with?(lower, "access-control-") -> conn
      lower == "content-encoding" -> copy_encoding(conn, value)
      true -> Plug.Conn.put_resp_header(conn, lower, value)
    end
  end

  # `accept-encoding: identity` is a request, not a guarantee. An upstream or
  # an intermediary that compresses anyway used to have its `content-encoding`
  # stripped while the compressed bytes were relayed verbatim — handing the
  # client gzip it had been told was plaintext. Dropping the header is only
  # safe when it says nothing.
  defp copy_encoding(conn, value) do
    if identity_encoding?(value) do
      conn
    else
      :telemetry.execute(
        [:ixway, :egress, :unexpected_content_encoding],
        %{count: 1},
        %{}
      )

      Plug.Conn.put_resp_header(conn, "content-encoding", value)
    end
  end

  defp identity_encoding?(value) do
    String.downcase(String.trim(value)) in ["", "identity"]
  end
end
