defmodule IxwayWeb.Plugs.Gateway.Cache do
  @moduledoc """
  Looks up and stores replayable responses for eligible gateway requests.
  A hit retains the original response bytes but incurs no new provider usage.
  """

  alias Ixway.Egress
  alias Ixway.Egress.ProviderFailure
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Registry
  alias Ixway.Gateway.RoutingDecision
  alias Ixway.SemanticCache
  alias IxwayWeb.Plugs.Gateway.Response
  alias IxwayWeb.Plugs.Gateway.Upstream

  @doc "Returns the updated decision and any replay candidate, pending the final authority check."
  @spec lookup(context :: map(), backend :: Backend.t(), target :: RoutingDecision.target()) ::
          {map(), map() | nil}
  def lookup(%{stream: true} = context, _backend, _target), do: {context, nil}

  def lookup(context, backend, target) do
    if semantic_cacheable?(context, backend) do
      {identity, input} = semantic_cache_identity(context, backend, target)

      case SemanticCache.lookup(identity, input) do
        {:hit, cached, decision} ->
          semantic_cached_response(context, cached, decision)

        {:miss, decision} ->
          {%{context | decision: %{context.decision | semantic_cache: decision}}, nil}
      end
    else
      {context, nil}
    end
  end

  defp semantic_cached_response(context, cached, decision) do
    if ProviderFailure.safety_refusal?(cached.body) do
      decision = Map.merge(decision, %{verdict: :fallback, reason: :provider_refusal})
      {%{context | decision: %{context.decision | semantic_cache: decision}}, nil}
    else
      {%{context | decision: %{context.decision | semantic_cache: decision}}, cached}
    end
  end

  @doc "Relays a reauthorized hit with zero new provider usage and settles the request."
  @spec serve(
          context :: map(),
          target :: RoutingDecision.target(),
          cached :: map(),
          attempts_rev :: [map()]
        ) :: Plug.Conn.t()
  def serve(context, target, cached, attempts_rev) do
    now = DateTime.utc_now()

    result = %Egress.Result{
      http_status: cached.http_status,
      headers: [{"x-ixway-semantic-cache", "hit"} | cached.headers],
      body: cached.body,
      chunk_timings: [],
      upstream_started_at: now,
      first_byte_at: now,
      completed_at: now,
      # No provider call occurred. The cached response bytes retain the source
      # provider's usage for client compatibility, but ledger truth is zero.
      usage: zero_provider_usage(),
      relay: %{us: 0, chunks: 1},
      relayed: true,
      # The bytes are an earlier provider answer; this request made no call.
      origin: :gateway
    }

    conn = Response.relay_buffered(context.conn, result)
    attempts = Enum.reverse([%{target: target, outcome: :semantic_cache} | attempts_rev])
    Response.settle(context, conn, result, attempts, nil)
  end

  @doc "Stores a complete, replayable success with the original provider usage and cost."
  @spec store(
          context :: map(),
          backend :: Backend.t(),
          target :: RoutingDecision.target(),
          result :: Egress.Result.t()
        ) :: :ok | {:error, term()}
  def store(%{stream: true}, _backend, _target, _result), do: :ok

  def store(context, backend, target, %Egress.Result{} = result) do
    if semantic_cacheable?(context, backend) and cache_response_complete?(result) and
         SemanticCache.Request.replayable?(result.body, context.dialect_id) do
      {identity, input} = semantic_cache_identity(context, backend, target)
      source_usage = Response.source_usage(context, result)

      SemanticCache.put(identity, input, %{
        http_status: result.http_status,
        headers: result.headers,
        body: result.body,
        usage: source_usage,
        source_request_id: context.request_id,
        source_cost_micro: semantic_source_cost_micro(context, target, source_usage)
      })
    else
      :ok
    end
  end

  defp cache_response_complete?(result) do
    result.http_status in 200..299 and is_nil(result.error) and is_binary(result.body) and
      not ProviderFailure.safety_refusal?(result.body) and
      not (result.copy_truncated or result.client_closed or result.upstream_dropped or
             result.gateway_cut)
  end

  defp semantic_source_cost_micro(_context, _target, nil), do: nil

  defp semantic_source_cost_micro(context, target, usage) do
    case Registry.dispatch_backend(target.backend) do
      {:ok, %{codex_account_id: id}} when is_binary(id) -> nil
      {:ok, %{subscription: config}} when is_map(config) -> nil
      _ -> semantic_catalog_cost_micro(context, target, usage)
    end
  end

  defp semantic_catalog_cost_micro(context, target, usage) do
    case Ixway.Pricing.cost(target.model, usage, context.requested_at, target.backend) do
      %{unpriced: false, cost_usd: %Decimal{} = cost} ->
        cost
        |> Decimal.mult(1_000_000)
        |> Decimal.round(0, :half_up)
        |> Decimal.to_integer()

      _unpriced ->
        nil
    end
  end

  defp semantic_cacheable?(context, backend) do
    semantic_cache_key?(context.key) and SemanticCache.exact_enabled?() and
      context.dialect_id in [:anthropic, :openai_chat] and backend.auth == :none and
      byte_size(context.raw_body) <= 65_536 and backend.credentials == [] and
      is_nil(backend.codex_account_id) and is_nil(backend.subscription) and
      SemanticCache.Request.cacheable?(Upstream.parsed!(context))
  end

  # ADR-0271: an observe-only key neither reads nor writes the response cache.
  defp semantic_cache_key?(key),
    do: key.role not in ["qualification", "intelligence_check"] and not Key.observe_only?(key)

  defp semantic_cache_identity(context, backend, target) do
    parsed = Upstream.parsed!(context)
    deployment = Upstream.deployment_identity(backend)

    scope = %{
      version: SemanticCache.version(),
      tenant: context.key.id,
      backend: target.backend,
      model: target.model,
      dialect: context.dialect_id,
      treatment: :crypto.hash(:sha256, context.forwarded_body),
      authority: context.decision.feature_values[:qualification],
      protocol_headers: Upstream.forward_headers(context.conn, backend, context.key)
    }

    identity = SemanticCache.Request.identity(parsed, scope, deployment)
    # Embedding is never part of the exact identity. Gateway reuse remains
    # exact-only until a separately qualified semantic domain is accepted.
    {identity, SemanticCache.Request.embedding_text(parsed)}
  end

  defp zero_provider_usage do
    %{
      "input_tokens" => 0,
      "output_tokens" => 0,
      "cache_read_tokens" => 0,
      "cache_write_5m_tokens" => 0,
      "cache_write_1h_tokens" => 0,
      "reasoning_tokens" => 0,
      "input_includes_cached" => false
    }
  end
end
