defmodule IxwayWeb.Plugs.Gateway.Response do
  @moduledoc """
  Sends gateway replies and hands completed attempts to observation.

  An already committed stream carries subsequent errors in-band. The
  observation records the effective outcome even when HTTP status is fixed.
  """

  import Plug.Conn

  alias Ixway.Dialect.Gemini
  alias Ixway.Egress
  alias Ixway.Gateway.CaptureContext
  alias Ixway.Gateway.ClaudeSubscriptionRelay
  alias Ixway.Gateway.Refusal
  alias Ixway.Gateway.Registry
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.PromptCache
  alias Ixway.RateLimiter
  alias Ixway.Shape
  alias IxwayWeb.Plugs.Gateway.Ingress
  alias IxwayWeb.Plugs.Gateway.StoredOwnership
  alias IxwayWeb.Plugs.Gateway.Upstream

  @doc "Prefers the usage override and otherwise reads provider meters from the buffered body."
  @spec source_usage(context :: map(), result :: Egress.Result.t()) :: map() | nil
  def source_usage(_context, %Egress.Result{usage: usage}) when is_map(usage), do: usage

  def source_usage(context, %Egress.Result{} = result) do
    case context.dialect.extract_usage(false, result.http_status, result.body) do
      {usage, _raw} when is_map(usage) -> usage
      _missing -> nil
    end
  end

  # Byte-exact relay of a buffered upstream error. Sobelow's
  # XSS check does not apply: this is a proxy deliberately relaying upstream
  # bytes under the upstream's own content-type (JSON/SSE, never HTML) —
  # rewriting them would be exactly the failure a faithful relay avoids.
  @doc "Sends buffered upstream bytes or the error frame required by a committed stream."
  @spec relay_buffered(conn :: Plug.Conn.t(), result :: Egress.Result.t()) :: Plug.Conn.t()
  # sobelow_skip ["XSS.SendResp"]
  def relay_buffered(conn, %Egress.Result{} = result) do
    if Egress.Keepalive.committed_dialect(conn) do
      Egress.Keepalive.error_frame(conn, result.body)
    else
      conn
      |> Egress.Passthrough.copy_response_headers(result.headers)
      |> send_resp(result.http_status, result.body)
    end
  end

  # A spent budget answers as each provider answers its own spend cap: a 429
  # in the client's dialect, OpenAI's `insufficient_quota` on the OpenAI
  # wires, `rate_limit_error` on Anthropic's, `RESOURCE_EXHAUSTED` on
  # Gemini's. `retry-after` is the time to the window's reset, as on every
  # gateway 429, and `x-should-retry: false` stops the OpenAI and Anthropic
  # SDKs (and so Claude Code and Codex) retrying a refusal no retry can
  # clear. `x-ixway-budget-reset` keeps the instant. ADR-0302 supersedes
  # ADR-0018's 403: the SDK header keeps a budget apart from a rate limit
  # without leaving the status providers use for a spent quota.
  @doc "Reports an exhausted budget with its exact reset instant and retry policy."
  @spec budget_refusal(
          conn :: Plug.Conn.t(),
          admission :: map(),
          refusal :: map(),
          model :: String.t()
        ) :: Plug.Conn.t()
  def budget_refusal(conn, admission, refusal, model) do
    message = Refusal.budget_message(refusal)
    count_refusal("budget")

    {status, body} =
      admission.dialect.error_body(:rate_limit_error, message, admission.request_id)

    conn
    |> put_resp_header("x-ixway-budget-reset", Refusal.reset_header(refusal))
    |> put_resp_header(
      "retry-after",
      Integer.to_string(Refusal.budget_retry_after(refusal.resets_at))
    )
    |> put_resp_header("x-should-retry", "false")
    |> json_resp(status, quota_body(admission.dialect_id, body))
    |> observe_refusal(%{
      key: refusal.key,
      dialect_id: admission.dialect_id,
      requested_at: admission.requested_at,
      request_id: admission.request_id,
      model: model,
      error: Refusal.budget_error(refusal, message)
    })
  end

  # OpenAI's own spend-cap refusal: type and code `insufficient_quota`.
  @openai_wires [:openai_chat, :openai_completions, :openai_embeddings, :responses]

  defp quota_body(dialect_id, %{"error" => error} = body) when dialect_id in @openai_wires,
    do: %{
      body
      | "error" => %{error | "type" => "insufficient_quota", "code" => "insufficient_quota"}
    }

  defp quota_body(_dialect_id, body), do: body

  ## Settlement

  @doc "Records the selected target and relay outcome and returns the latest connection."
  @spec settle(
          context :: map(),
          conn :: Plug.Conn.t(),
          result :: Egress.Result.t(),
          attempts :: [map()],
          error_status :: integer() | nil
        ) :: Plug.Conn.t()
  def settle(context, conn, %Egress.Result{} = result, attempts, error_status) do
    selected = selected_target(attempts)

    decision = %{
      context.decision
      | attempts: attempts,
        selected: selected || context.decision.selected
    }

    # Carries who authored the body to settlement (ADR-0295) inside the
    # existing relay map: the envelope sits on the flatmap boundary.
    {relay, decision} =
      result.relay
      |> Map.put(:origin, result.origin)
      |> StoredOwnership.record(decision, context, result, selected)

    emit_settled(context, %{
      resolved_model: selected && selected.model,
      backend_id: selected && selected.backend,
      egress_path: egress_path(context, selected),
      routing_decision: decision,
      status: settle_status(result, error_status, stream_error_event?(context, result)),
      http_status: result.http_status,
      response_headers: result.headers,
      response_body: result.body,
      chunk_timings: result.chunk_timings,
      relay: relay,
      usage_override: result.usage,
      interrupted:
        result.client_closed or result.upstream_dropped or result.gateway_cut or
          stream_interrupted?(context, result),
      error: cut_error(result),
      request_ids: %{
        ours: context.request_id,
        upstream: result.upstream_request_id,
        usage_permit: Map.get(context, :usage_permit)
      },
      upstream_started_at: result.upstream_started_at,
      first_byte_at: result.first_byte_at,
      completed_at: result.completed_at
    })

    conn
  end

  @doc "Settles a gateway failure without fabricating upstream headers or timing."
  @spec settle_gateway_error(
          context :: map(),
          conn :: Plug.Conn.t(),
          status :: integer(),
          attempts :: [map()],
          message :: String.t()
        ) :: Plug.Conn.t()
  def settle_gateway_error(context, conn, http_status, attempts, message) do
    emit_settled(context, %{
      routing_decision: %{context.decision | attempts: attempts},
      status: :gateway_error,
      http_status: http_status,
      request_ids: %{ours: context.request_id, usage_permit: Map.get(context, :usage_permit)},
      error: %{"message" => message},
      response_headers: [],
      chunk_timings: [],
      relay: %{us: 0, chunks: 0},
      completed_at: DateTime.utc_now()
    })

    conn
  end

  # Everything the hot path knows, in one emission (the only door to
  # the observation plane). `fields` carries the outcome-specific values.
  defp emit_settled(context, fields) do
    base = %Envelope{
      key: context.key,
      auth_mode: context.auth_mode,
      session: context.capture,
      ingress_dialect: context.dialect_id,
      method: context.conn.method,
      path: request_path_with_query(context.conn),
      request_headers:
        Enum.reject(context.conn.req_headers, fn {name, _} ->
          name in ~w(x-ixway-quote x-ixway-receipt-token)
        end),
      request_body: context.raw_body,
      requested_model: context.decision.requested_model,
      egress_path: :passthrough,
      stream: context.stream,
      client_retry_count: retry_count(context.conn),
      requested_at: context.requested_at,
      inflight_at_dispatch: context.inflight_at_dispatch,
      shape: shape_for_envelope(context, fields[:egress_path]),
      interrupted: false,
      status: :ok
    }

    fields = Map.update(fields, :request_ids, %{ours: context.request_id}, & &1)
    ids = Map.put(fields.request_ids, :usage_permit, Map.get(context, :usage_permit))

    base
    |> struct!(Map.to_list(Map.put(fields, :request_ids, ids)))
    |> emit_observation()
  end

  defp emit_observation(%Envelope{auth_mode: :claude_subscription_relay} = envelope) do
    envelope |> Ingress.protect_subscription() |> Observe.emit()
  end

  defp emit_observation(envelope), do: Observe.emit(envelope)

  # Translation egress re-encodes the request from `parsed_body`, which is
  # the client's own structure — so a body shaping changed never reaches the
  # wire on that path. Recording `shaped` for it would claim a rewrite that
  # did not happen; the outcome says so instead, and no forwarded body is
  # kept. (Shaping × translation is an open design question; this is the
  # honest answer until it is designed.)
  defp shape_for_envelope(%{shape: nil}, _path), do: nil

  defp shape_for_envelope(%{shape: shape, prompt_cache: prompt_cache}, :req_llm) do
    shape
    |> Shape.Result.to_envelope()
    |> Map.put(:forwarded_body, nil)
    |> Map.update!(:outcome, fn
      :shaped -> :translation_unapplied
      other -> other
    end)
    |> Map.put(:prompt_cache, PromptCache.to_envelope(prompt_cache, :req_llm))
  end

  defp shape_for_envelope(
         %{shape: shape, prompt_cache: prompt_cache, raw_body: raw_body},
         egress_path
       ) do
    shape
    |> Shape.Result.to_envelope()
    |> Map.put(:forwarded_body, if(shape.body == raw_body, do: nil, else: shape.body))
    |> Map.put(:prompt_cache, PromptCache.to_envelope(prompt_cache, egress_path))
  end

  defp selected_target(attempts) do
    attempts
    |> Enum.reverse()
    |> Enum.find_value(fn attempt ->
      case attempt.outcome do
        :relayed -> attempt.target
        :semantic_cache -> attempt.target
        {:upstream_status, _status} -> attempt.target
        {:provider_refusal, _status} -> attempt.target
        {:provider_rejected, _code} -> attempt.target
        # A relayed saturation error is still this backend's answer — without
        # this clause the settled row loses backend attribution.
        {:saturated, _status} -> attempt.target
        _ -> nil
      end
    end)
  end

  defp settle_status(%Egress.Result{client_closed: true}, _error_status, _stream_error?),
    do: :client_cancelled

  # The gateway ended it: a stopping node's drain deadline (ADR-0196).
  defp settle_status(%Egress.Result{gateway_cut: true}, _error_status, _stream_error?),
    do: :gateway_error

  # An upstream that died mid-body is an upstream error even though the
  # relayed prefix went out with a 200 — recording it :ok would make the
  # observation plane assert a success that did not happen.
  defp settle_status(%Egress.Result{upstream_dropped: true}, _error_status, _stream_error?),
    do: :upstream_error

  defp settle_status(_result, _error_status, true), do: :upstream_error
  defp settle_status(_result, nil, false), do: :ok
  defp settle_status(_result, _error_status, false), do: :upstream_error

  defp cut_error(%Egress.Result{gateway_cut: true, gateway_cut_reason: reason})
       when reason in [:authority_revoked, :request_deadline, :authority_unavailable] do
    {_, message} = Egress.StreamEnd.cancellation_error(reason)
    %{"type" => to_string(reason), "message" => message}
  end

  defp cut_error(%Egress.Result{gateway_cut: true}),
    do: %{"type" => "gateway_restart", "message" => Egress.StreamEnd.restart_message()}

  defp cut_error(_result), do: nil

  # HTTP status is committed before a streamed provider can report an
  # application-level failure. Anthropic sends that failure as a typed SSE
  # event and intentionally omits `message_stop`; retain HTTP 200 as wire
  # truth while recording the request outcome as upstream_error. The bounded
  # response copy is interpreted structurally in Observe.Settlement, off the
  # request path, to populate the error map.
  defp stream_error_event?(
         %{stream: true, dialect_id: dialect},
         %Egress.Result{http_status: 200, body: body}
       )
       when is_binary(body),
       do: Egress.StreamEnd.error_event?(dialect, body)

  defp stream_error_event?(_context, _result), do: false

  defp egress_path(_context, nil), do: :passthrough

  # Asks `Upstream.egress_module/2` rather than re-deriving "did this go out verbatim"
  # from the dialects. The two answers used to be written twice and agreed by
  # coincidence; ADR-0036's completions label breaks that coincidence, and a
  # settled row claiming `req_llm` for bytes that were relayed untouched is a
  # lie about the egress path in the one place an operator reads it.
  defp egress_path(context, %{backend: backend_id}) do
    case Registry.dispatch_backend(backend_id) do
      {:ok, backend} -> path_for(Upstream.egress_module(context, backend))
      :error -> :passthrough
    end
  end

  defp path_for({:ok, Egress.Passthrough}), do: :passthrough
  defp path_for(_translated), do: :req_llm

  # A stream that ended without its dialect's terminator and without a client
  # abort is an upstream drop, excluded from threads and priced as waste. The
  # body copy is ingress-shaped on both egress paths, so the terminator is
  # keyed on the *ingress* dialect. Runs at settlement, never on the relay;
  # the terminators and windows live in `Egress.StreamEnd`, shared with the
  # egress paths' end-of-relay check so the two cannot drift.
  #
  # A capped copy may not contain the terminator at all, so it is read as
  # completed rather than mispriced as interrupted waste.
  defp stream_interrupted?(_context, %Egress.Result{copy_truncated: true}), do: false

  defp stream_interrupted?(
         %{stream: true, dialect_id: dialect},
         %Egress.Result{http_status: 200, body: body}
       )
       when is_binary(body),
       do: not Egress.StreamEnd.terminated?(dialect, body)

  defp stream_interrupted?(_context, _result), do: false

  defp retry_count(conn) do
    case get_req_header(conn, "x-stainless-retry-count") do
      [value | _] ->
        case Integer.parse(value) do
          {count, _} -> count
          :error -> nil
        end

      [] ->
        nil
    end
  end

  # A `key` query parameter is a credential (a Gemini client's Ixway key,
  # ADR-0294), so it is never part of the recorded path.
  defp request_path_with_query(%Plug.Conn{private: %{ixway_claude_subscription: true}} = conn) do
    if conn.query_string == "beta=true",
      do: conn.request_path <> "?beta=true",
      else: conn.request_path
  end

  defp request_path_with_query(conn) do
    case Gemini.forwardable_query(conn.query_string) do
      "" -> conn.request_path
      query -> conn.request_path <> "?" <> query
    end
  end

  ## Error replies (never HTML)

  @doc "Renders the dialect-specific error on the current connection."
  @spec error_reply(
          conn :: Plug.Conn.t(),
          dialect :: module(),
          kind :: atom(),
          message :: String.t(),
          request_id :: String.t() | nil
        ) :: Plug.Conn.t()
  def error_reply(conn, dialect, kind, message, request_id) do
    {status, body} = dialect.error_body(kind, message, request_id)
    json_resp(conn, status, body)
  end

  # A missing key and a key that does not authenticate are different
  # mistakes: the first is a harness that was never pointed at a key, the
  # second a key that was mistyped or revoked. Both keep the 401 and the
  # `authentication_error` type clients match on. Neither is recorded as a
  # ledger row — the sender is unauthenticated, so a row per refusal would
  # let anyone write to the ledger — and both are counted instead.
  @doc "Counts authentication failures without writing unauthenticated ledger rows."
  @spec auth_refusal(
          conn :: Plug.Conn.t(),
          dialect :: module(),
          reason :: atom(),
          request_id :: String.t() | nil
        ) :: Plug.Conn.t()
  def auth_refusal(conn, dialect, :authority_unavailable, request_id) do
    count_refusal("authority_unavailable")

    {_status, body} =
      dialect.error_body(
        :overloaded_error,
        "Credential authority is temporarily unavailable. Retry shortly.",
        request_id
      )

    conn |> put_resp_header("retry-after", "5") |> json_resp(503, body)
  end

  def auth_refusal(conn, dialect, reason, request_id) do
    count_refusal("auth")
    error_reply(conn, dialect, :authentication_error, auth_message(reason), request_id)
  end

  defp auth_message(:no_key),
    do:
      "No ixway key presented. Send your key in the x-ixway-key header, " <>
        "the x-api-key header, or Authorization: Bearer."

  defp auth_message(:relay_key_required),
    do: "Send an active Ixway key in x-ixway-key to use the subscription relay."

  defp auth_message(_unrecognised),
    do:
      "Key not recognised: it may be mistyped or revoked. Send an active ixway key " <>
        "in x-ixway-key, x-api-key, or Authorization: Bearer."

  # Names the model and says what makes one routable. The old sentence
  # ("no matching routing profile, alias or backend") read, to an operator
  # who had just declared a *performance* profile under `routing.profiles`,
  # as if that declaration should have been enough — it is not a route, and
  # nothing told them which of the three things that are was missing.
  @doc "Distinguishes an unroutable model from an installation with no configured backend."
  @spec no_route_message(model :: String.t()) :: String.t()
  def no_route_message(model) do
    if Registry.backends() == [] do
      "This gateway has no backends configured, so it cannot serve any model yet. " <>
        "An operator can add one in the ixway dashboard under Gateway › Providers & Models."
    else
      "No backend, alias or routing profile on this gateway serves model " <>
        "#{inspect(String.slice(model, 0, 100))}. A model is routable when a backend's " <>
        "`models` list in gateway.topology names it, or an alias or routing profile targets " <>
        "it there; a managed Codex model must also be in its account's policy, and the " <>
        "account active. GET /v1/models lists what this key can use right now."
    end
  end

  # Per-node, bounded to the reasons this plug names; `/metrics` exposes it
  # as `ixway_gateway_refusals_total{reason}`.
  @doc "Increments the bounded gateway refusal metric."
  @spec count_refusal(reason :: String.t()) :: :ok
  def count_refusal(reason),
    do: :telemetry.execute([:ixway, :gateway, :refused], %{count: 1}, %{reason: reason})

  @doc "Replies with the limiting dimension and time to retry, recording a bounded refusal sample."
  @spec rate_refusal(
          conn :: Plug.Conn.t(),
          admission :: map(),
          dimension :: :rpm | :tpm,
          retry_after :: non_neg_integer(),
          model :: String.t() | nil
        ) :: Plug.Conn.t()
  def rate_refusal(conn, admission, dimension, retry_after, model) do
    message = Refusal.rate_message(admission.key, dimension, retry_after)
    count_refusal(Atom.to_string(dimension))

    key =
      if conn.private[:ixway_claude_subscription],
        do: ClaudeSubscriptionRelay.capture_key(admission.key),
        else: admission.key

    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> error_reply(admission.dialect, :rate_limit_error, message, admission.request_id)
    |> observe_refusal(%{
      key: key,
      dialect_id: admission.dialect_id,
      requested_at: admission.requested_at,
      request_id: admission.request_id,
      model: model,
      error: Refusal.rate_error(admission.key, dimension, message)
    })
  end

  # A per-key policy refusal as a ledger row, so "why did my key stop?" has an
  # answer on the same pages as every other request. `status` stays
  # `gateway_error` — the stored vocabulary every rollup, audit and filter
  # already reads — and `error.dimension` is what presents it as a refusal.
  # No request body: a refused request was never answered, and a row that
  # carried one would hand session reconstruction and accretion a turn that
  # never happened.
  @doc "Samples a body-free policy refusal once per key, reason, UTC minute and node."
  @spec observe_refusal(conn :: Plug.Conn.t(), refusal :: map()) :: Plug.Conn.t()
  def observe_refusal(conn, refusal) do
    # One diagnostic row per key/reason/UTC minute/node, not one write per
    # denied retry. Every refusal still contributes to the reason metric.
    reason =
      refusal.error["dimension"] || refusal.error[:dimension] ||
        refusal.error["type"] || refusal.error[:type]

    case RateLimiter.hit({:policy_refusal, refusal.key.id, reason}, 60_000, 1) do
      {:allow, _} -> emit_refusal(conn, refusal)
      {:deny, _} -> conn
    end
  end

  defp emit_refusal(conn, refusal) do
    envelope = %Envelope{
      key: refusal.key,
      auth_mode: if(conn.private[:ixway_claude_subscription], do: :claude_subscription_relay),
      session: CaptureContext.build(conn, refusal.key, %{}),
      ingress_dialect: refusal.dialect_id,
      method: conn.method,
      path: request_path_with_query(conn),
      request_headers: conn.req_headers,
      requested_model: refusal.model,
      stream: false,
      status: :gateway_error,
      http_status: conn.status,
      error: refusal.error,
      response_headers: conn.resp_headers,
      response_body: conn.resp_body,
      chunk_timings: [],
      request_ids: %{ours: refusal.request_id, upstream: nil},
      # The body is the gateway's refusal; no provider was asked.
      relay: %{us: 0, chunks: 0, origin: :gateway},
      requested_at: refusal.requested_at,
      completed_at: DateTime.utc_now()
    }

    emit_observation(envelope)

    conn
  end

  # A keepalive that committed the response has already sent its status
  # line, so every later refusal or failure is the dialect's in-band error
  # event (ADR-0175); the ledger still records `status`.
  @doc "Sends JSON or uses an in-band error when a keepalive already committed the stream."
  @spec json_resp(conn :: Plug.Conn.t(), status :: integer(), body :: map()) :: Plug.Conn.t()
  def json_resp(conn, status, body) do
    if Egress.Keepalive.committed_dialect(conn) do
      Egress.Keepalive.error_frame(conn, body)
    else
      conn
      |> maybe_retry_after(status)
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end
  end

  @doc "Stores a fresh gateway request ID and returns it in the response headers."
  @spec put_request_id(conn :: Plug.Conn.t()) :: Plug.Conn.t()
  def put_request_id(conn) do
    request_id = Ecto.UUID.generate()

    conn
    |> put_private(:ixway_request_id, request_id)
    |> put_resp_header("x-ixway-request-id", request_id)
  end

  # Gateway-originated retryable statuses need Retry-After: Claude Code retries
  # up to ten times with backoff and honours it, and an unhinted 529 during a
  # backend outage produces exactly the retry storm a Retry-After exists to prevent.
  #
  # A reply that already knows its own horizon — a rate limit's window
  # remainder, a pooled account's quota reset — keeps it; the defaults are
  # for replies that do not. 529/503 get the shorter default on purpose: a
  # saturated backend recovers on a different timescale than a rate limit.
  defp maybe_retry_after(conn, status) when status in [429, 503, 529] do
    if get_resp_header(conn, "retry-after") == [],
      do: put_resp_header(conn, "retry-after", default_retry_after(status)),
      else: conn
  end

  defp maybe_retry_after(conn, _status), do: conn

  defp default_retry_after(429), do: "1"
  defp default_retry_after(_overloaded), do: "5"
end
