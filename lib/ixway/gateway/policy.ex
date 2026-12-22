defmodule Ixway.Gateway.Policy do
  @moduledoc """
  Selects which routing policy a request is routed under.

  `Ixway.Gateway.Router.route/2` accepts a `policy` transform, and the plug
  has to pass one: otherwise `policy_id` is always `"default"` and
  `policy_source` is a struct default that no code path changes. Treating a
  holdout as "a config change" would then be optimistic: it would be plug
  surgery first.

  So a policy is declared in config, selected per request, and recorded on
  the row — which makes the holdout needed to isolate *sidecar incremental*
  savings a config edit and a report, not a rewrite.

  ## Declaring policies

      config :ixway, Ixway.Gateway,
        policies: [
          # `local_only` is a worked example, not a fixture: it drops cloud
          # candidates, which is exactly the shape a "route as if the sidecar
          # were absent" policy takes.
          %{id: :local_only, source: :holdout, exclude_engines: [:cloud]}
        ],
        holdout: %{fraction: 0.05, policy: :local_only}

  ## Why the holdout is assigned by session, not by request

  A holdout is an A/B test and its unit has to be the thing being measured. A
  conversation whose requests flip between policies mid-thread measures
  nothing — its savings are a blend, its prefix chain spans both arms, and
  neither arm's number survives contact with a CFO. Assignment hashes the
  session id, so a conversation is in or out for its whole life, and the
  assignment is deterministic across nodes with no coordination.

  Traffic with no session id is never held out: it cannot be a stable unit,
  and silently sampling it would bias the comparison toward one-shots.

  ## Who may choose a policy

  A request's `x-ixway-policy` header is the client's, and the operator's
  `default_policy` and holdout are the operator's. So for an ordinary key the
  header may only **narrow** (`:narrow`): the requested policy's excluded
  engines are added to the policy the request would have had anyway, whose
  id, source and shaping flags stay. A header cannot leave a holdout, escape
  a local-only default, or opt a session out of shaping. A key the operator
  flags `policy_override` (`Ixway.Gateway.Key`, read from the key snapshot)
  may switch policy outright (`:override`), as an operator debugging a policy
  or the bench needs to.
  """

  alias Ixway.Gateway.RoutingDecision

  @sources [:baseline, :oss_default, :sidecar, :holdout]

  @type t :: %{
          required(:id) => atom() | String.t(),
          required(:source) => :baseline | :oss_default | :sidecar | :holdout,
          optional(:exclude_engines) => [atom()],
          # Request shaping: `false` opts this policy's sessions **out** of the
          # shaping arm — a holdout. It is an opt-out only; `true` is
          # accepted and inert, because the operator's `shaping.enabled`
          # switch is what arms shaping and a stock deployment declares no
          # policies at all, so requiring one here would make the switch
          # unreachable. Session-hashed like everything else in this module,
          # for the same reason: a session that flipped arms mid-life would
          # bust the provider's prompt cache and corrupt the measurement.
          optional(:shape) => boolean(),
          optional(:cache_discipline) => boolean(),
          optional(:measured_routing) => boolean()
        }

  @typedoc "What a request's policy header may do: switch policy, or only add exclusions."
  @type authority :: :override | :narrow

  @doc """
  The policy for this request, as `{id, transform}` for `Router.route/2`, or
  `nil` when the default applies. `resolve/3` then `transform/1`.
  """
  @spec for_request(
          requested :: String.t() | nil,
          session_id :: String.t() | nil,
          authority :: authority()
        ) ::
          {atom() | String.t(), (RoutingDecision.t() -> RoutingDecision.t())} | nil
  def for_request(requested, session_id, authority \\ :narrow),
    do: requested |> resolve(session_id, authority) |> transform()

  @doc "What `key`'s policy header may do: `:override` only for an operator-flagged key."
  @spec authority(key :: map() | nil) :: authority()
  def authority(%{policy_override: true}), do: :override
  def authority(_key), do: :narrow

  @doc """
  The declared policy this request falls under, or `nil` for the default.

  Under `:override` precedence is explicit request over sampled holdout over
  the configured default policy: an operator debugging a specific policy
  must not have their choice silently overridden by sampling. Under
  `:narrow` (the default) the sampled holdout or default policy stands and
  the requested policy only adds its excluded engines. Resolved once per
  request and read by both routing and shaping, so the two can never
  disagree about which policy a session is on.
  """
  @spec resolve(
          requested :: String.t() | nil,
          session_id :: String.t() | nil,
          authority :: authority()
        ) :: t() | nil
  def resolve(requested, session_id, authority \\ :narrow)

  def resolve(requested, session_id, :override),
    do: explicit(requested) || sampled(session_id) || default_policy()

  def resolve(requested, session_id, :narrow),
    do: narrow(sampled(session_id) || default_policy(), explicit(requested))

  # Only exclusions travel from the requested policy. With nothing to add,
  # the request is exactly where it would have been.
  defp narrow(base, nil), do: base

  defp narrow(base, requested) do
    held = excluded(base)

    case excluded(requested) -- held do
      [] ->
        base

      added when is_nil(base) ->
        %{id: requested.id, source: :oss_default, exclude_engines: added}

      added ->
        Map.put(base, :exclude_engines, held ++ added)
    end
  end

  defp excluded(nil), do: []
  defp excluded(policy), do: Map.get(policy, :exclude_engines, [])

  @doc "A resolved policy as the `{id, transform}` pair `Router.route/2` takes."
  @spec transform(t() | nil) ::
          {atom() | String.t(), (RoutingDecision.t() -> RoutingDecision.t())} | nil
  def transform(nil), do: nil
  def transform(policy), do: {policy.id, &apply_policy(&1, policy)}

  @doc """
  Returns the stable experiment key carried by a request session assertion.

  The plug generates an id when the client supplies none, but that value lasts
  for one request only. Treating it as a session would sample those calls per
  request and violate the experiment unit while looking perfectly valid.
  """
  @spec assignment_key(session :: map()) :: String.t() | nil
  def assignment_key(%{source: "generated"}), do: nil
  def assignment_key(%{id: id}) when is_binary(id), do: id
  def assignment_key(_session), do: nil

  @doc "Validates policy and experiment configuration at registry boot."
  @spec validate!() :: :ok
  def validate!, do: validate!(Application.get_env(:ixway, Ixway.Gateway, []))

  @doc "Checks policy identifiers, sources, default selection and experiment holdout settings."
  @spec validate!(keyword()) :: :ok
  def validate!(config) do
    declared = policies(config)
    ids = Enum.map(declared, &Map.get(&1, :id))

    if Enum.any?(declared, &(is_nil(&1[:id]) or &1[:source] not in @sources)) do
      raise ArgumentError,
            "every gateway policy needs an id and source in #{inspect(@sources)}"
    end

    if length(ids) != length(Enum.uniq(ids)) do
      raise ArgumentError, "gateway policy ids must be unique"
    end

    validate_default!(declared, config)
    validate_holdout!(declared, config)
    :ok
  end

  defp explicit(nil), do: nil

  defp explicit(requested) do
    Enum.find(policies(), fn policy -> to_string(policy.id) == requested end)
  end

  defp sampled(nil), do: nil

  defp sampled(session_id) do
    with %{} = holdout <- config()[:holdout],
         fraction when is_number(fraction) and fraction > 0 <- holdout[:fraction],
         true <- in_holdout?(session_id, fraction) do
      Enum.find(policies(), fn policy -> policy.id == holdout[:policy] end)
    else
      _not_held_out -> nil
    end
  end

  defp default_policy do
    case config()[:default_policy] do
      nil -> nil
      id -> Enum.find(policies(), &(&1.id == id))
    end
  end

  defp validate_default!(declared, config) do
    case config[:default_policy] do
      nil -> :ok
      id -> fetch_policy!(declared, id, "default_policy")
    end
  end

  defp validate_holdout!(declared, config) do
    case config[:holdout] do
      nil ->
        :ok

      %{fraction: fraction, policy: id}
      when is_number(fraction) and fraction >= 0 and fraction <= 1 ->
        policy = fetch_policy!(declared, id, "holdout policy")

        if policy.source != :holdout do
          raise ArgumentError,
                "configured holdout policy #{inspect(id)} must have source: :holdout"
        end

      other ->
        raise ArgumentError,
              "holdout must be %{fraction: 0.0..1.0, policy: id}; got #{inspect(other)}"
    end
  end

  defp fetch_policy!(declared, id, field) do
    Enum.find(declared, &(&1.id == id)) ||
      raise ArgumentError, "#{field} names undeclared gateway policy #{inspect(id)}"
  end

  # Deterministic and stable: the same session lands the same way on every
  # node and after every restart, which is what makes the two arms comparable
  # over a quarter rather than over a deploy.
  defp in_holdout?(session_id, fraction) do
    <<bucket::unsigned-integer-32, _rest::binary>> = :crypto.hash(:sha256, session_id)
    rem(bucket, 10_000) < fraction * 10_000
  end

  defp apply_policy(decision, policy) do
    excluded_engines = Map.get(policy, :exclude_engines, [])

    {dropped, kept} =
      Enum.split_with(decision.candidates, &excluded_engine?(&1, excluded_engines))

    %{
      decision
      | candidates: kept,
        policy_source: Map.get(policy, :source, :oss_default),
        feature_values:
          if(Map.get(policy, :measured_routing, true),
            do: decision.feature_values,
            else: Map.put(decision.feature_values, :routing_arm, :declared)
          ),
        excluded: decision.excluded ++ Enum.map(dropped, &%{target: &1, reason: :policy})
    }
  end

  defp excluded_engine?(_target, []), do: false

  defp excluded_engine?(%{backend: id}, engines) do
    case Ixway.Gateway.Registry.dispatch_backend(id) do
      {:ok, backend} -> backend.engine in engines
      :error -> false
    end
  end

  defp policies, do: policies(config())
  defp policies(config), do: config |> Keyword.get(:policies, []) |> Enum.map(&Map.new/1)

  defp config do
    case Process.whereis(Ixway.Gateway.Registry) do
      nil -> Application.get_env(:ixway, Ixway.Gateway, [])
      _pid -> Ixway.Gateway.Registry.config()
    end
  end
end
