defmodule Ixway.Gateway.RoutingDecision do
  @moduledoc """
  The recorded outcome of route resolution: every candidate considered, every
  exclusion and why, the selected target, and the policy that produced it.

  Recorded with replay fidelity (docs/architecture.md#routing-placement-and-authority) — the decision rides the
  request and lands in the trace so alternative policies can be evaluated
  retroactively. `policy_source` is the billing-side tag: it is what
  makes sidecar-incremental savings computable when a holdout exists.
  """

  defstruct requested_model: nil,
            resolved_via: nil,
            decision_id: nil,
            intent: nil,
            constraints: %{},
            feature_values: %{},
            artifact_generation: nil,
            threshold: nil,
            scores: [],
            fallback: nil,
            strategy: nil,
            semantic_cache: nil,
            economic_admission: nil,
            reason: nil,
            candidates: [],
            excluded: [],
            selected: nil,
            attempts: [],
            policy_id: :default,
            policy_source: :oss_default,
            candidate_states: []

  @type target :: %{backend: String.t(), model: String.t()}
  @type exclusion :: %{target: target(), reason: atom()}

  @typedoc """
  What the intent's routing strategy computed, and whether it got its way.

  `agrees` compares the strategy's head against the target actually
  dispatched, so a shadow run's disagreement rate is readable per intent
  without re-deriving anything.
  """
  @type strategy :: %{
          module: String.t(),
          mode: :shadow | :enforce,
          replay: map(),
          ranked: [target()],
          agrees: boolean()
        }

  @type t :: %__MODULE__{
          requested_model: String.t() | nil,
          resolved_via:
            :alias
            | :intent
            | :mapped_intent
            # ADR-0086: which level's default turned a plain model into an
            # intent request. `constraints.policy` carries the ids and path
            # behind the two new ones; the key level records no `policy`.
            | :key_default_intent
            | :principal_default_intent
            | :unit_default_intent
            # ADR-0250 decision 4: the key's project; `constraints.policy`
            # carries its `project_id`.
            | :project_default_intent
            | :internal_service
            | :explicit
            | nil,
          candidates: [target()],
          excluded: [exclusion()],
          selected: target() | nil,
          attempts: [%{target: target(), outcome: term()}],
          policy_id: atom() | String.t(),
          policy_source: :baseline | :oss_default | :sidecar | :holdout,
          strategy: strategy() | nil,
          candidate_states: [map()]
        }

  @doc "Serializes for the trace row (JSON-safe)."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = decision) do
    %{
      requested_model: decision.requested_model,
      resolved_via: decision.resolved_via,
      decision_id: decision.decision_id,
      intent: decision.intent,
      constraints: decision.constraints,
      feature_values: decision.feature_values,
      artifact_generation: decision.artifact_generation,
      threshold: decision.threshold,
      scores: decision.scores,
      fallback: decision.fallback,
      strategy: strategy_to_map(decision.strategy),
      semantic_cache: decision.semantic_cache,
      economic_admission: decision.economic_admission,
      reason: decision.reason,
      candidates: decision.candidates,
      excluded: Enum.map(decision.excluded, &exclusion_to_map/1),
      selected: decision.selected,
      attempts:
        Enum.map(decision.attempts, fn %{target: t, outcome: o} ->
          %{target: t, outcome: outcome_to_map(o)}
        end),
      policy_id: to_string(decision.policy_id),
      policy_source: decision.policy_source,
      candidate_states: decision.candidate_states
    }
  end

  # Most exclusion reasons are atoms; two are tuples that name what was
  # missing — `{:capability_class, floor}` and `{:missing_capability, cap}`.
  # Jason has no encoder for a tuple, so persisting one raised inside the
  # observe writer's batch and the request was never recorded at all. ADR-0083
  # makes a capability-class exclusion the ordinary case (the requested
  # model's class raises the floor over a pool's efficient tier), so this is
  # now on the common path. The kind stays in `reason`, where every reader
  # already expects a string; what it named moves to `detail`.
  defp exclusion_to_map(%{target: target, reason: {kind, detail}}),
    do: %{target: target, reason: to_string(kind), detail: to_string(detail)}

  defp exclusion_to_map(%{target: target, reason: reason}),
    do: %{target: target, reason: reason}

  # A strategy authors its own replay map and owes it JSON-safety. The one
  # term the *router* puts there is the boundary's verdict on a strategy that
  # raised, which is a tuple, so it is flattened here rather than at the call
  # site — the struct keeps the Elixir term a test can match on.
  defp strategy_to_map(nil), do: nil

  defp strategy_to_map(%{replay: replay} = strategy) do
    %{
      module: strategy.module,
      mode: to_string(strategy.mode),
      replay: Map.update(replay, :fallback, nil, &fallback_to_map/1),
      ranked: strategy.ranked,
      agrees: strategy.agrees
    }
  end

  defp fallback_to_map({:raised, exception}) when is_atom(exception),
    do: %{"kind" => "raised", "exception" => inspect(exception)}

  # An exit reason and a thrown value are whatever the strategy chose them to
  # be — a tuple, a pid, a struct — so neither is JSON on its own and both are
  # inspected here rather than trusted.
  defp fallback_to_map({:exited, reason}),
    do: %{"kind" => "exited", "reason" => inspect(reason)}

  defp fallback_to_map({:threw, value}),
    do: %{"kind" => "threw", "value" => inspect(value)}

  defp fallback_to_map(value)
       when is_nil(value) or is_atom(value) or is_binary(value) or is_number(value) or
              is_map(value),
       do: value

  defp fallback_to_map(other), do: inspect(other)

  @doc """
  Serializes one attempt outcome structurally.

  Previously this was `inspect/1`, which is where replay fidelity actually
  broke: `"{:diverted, 1, 1}"` is a sentence about a decision, not data about
  one. Evaluating an alternative policy means asking "was this backend at its
  limit, and by how much" — a question a string cannot answer without a parser
  for our own `inspect` output, which is not a wire format.
  """
  @spec outcome_to_map(term()) :: map()
  def outcome_to_map(:relayed), do: %{"kind" => "relayed"}

  def outcome_to_map({:capacity, reason}),
    do: %{"kind" => "capacity", "reason" => to_string(reason)}

  def outcome_to_map(:no_count_tokens_support), do: %{"kind" => "no_count_tokens_support"}

  def outcome_to_map({:diverted, depth, limit}),
    do: %{"kind" => "diverted", "inflight" => depth, "limit" => limit}

  def outcome_to_map({:diverted_model, depth, limit}),
    do: %{"kind" => "diverted_model", "inflight" => depth, "limit" => limit}

  def outcome_to_map({:diverted_slo, predicted, slo}),
    do: %{"kind" => "diverted_slo", "predicted_ms" => predicted, "slo_ms" => slo}

  def outcome_to_map({:engine_pressure, fact}) when is_map(fact),
    do: Map.put(fact, "kind", "engine_pressure")

  def outcome_to_map({:incapable, capability}),
    do: %{"kind" => "incapable", "capability" => to_string(capability)}

  def outcome_to_map({:skipped, {:missing_credential, backend, source}}),
    do: %{
      "kind" => "skipped",
      "reason" => "missing_credential",
      "backend" => to_string(backend),
      "source" => inspect(source)
    }

  def outcome_to_map({:skipped, reason}),
    do: %{"kind" => "skipped", "reason" => reason_to_string(reason)}

  # Distinct from `connect_error`: nothing was dialled, so a reader counting
  # backend failures must not count this one.
  def outcome_to_map({:build_error, reason}),
    do: %{"kind" => "build_error", "reason" => reason_to_string(reason)}

  def outcome_to_map({:upstream_status, status}) when is_integer(status),
    do: %{"kind" => "upstream_error", "http_status" => status}

  def outcome_to_map({:saturated, status}) when is_integer(status),
    do: %{"kind" => "saturated", "http_status" => status}

  def outcome_to_map({:connect_error, reason}),
    do: %{"kind" => "connect_error", "reason" => reason_to_string(reason)}

  def outcome_to_map({:provider_rejected, code}),
    do: %{"kind" => "provider_rejected", "code" => to_string(code)}

  def outcome_to_map({:provider_refusal, status}),
    do: %{"kind" => "provider_refusal", "http_status" => status}

  def outcome_to_map(other) when is_atom(other), do: %{"kind" => to_string(other)}

  # Open list: an outcome shape we have not enumerated is recorded rather than
  # dropped, so a new one is visible in the data before it is visible in code.
  def outcome_to_map(other), do: %{"kind" => "other", "detail" => inspect(other)}

  defp reason_to_string(reason) when is_atom(reason), do: to_string(reason)
  defp reason_to_string(reason), do: inspect(reason)
end
