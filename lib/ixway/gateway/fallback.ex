defmodule Ixway.Gateway.Fallback do
  @moduledoc """
  Conditional, opt-in model fallbacks within a routing profile's target pool.

  A reserved target never participates in ordinary strategy ranking or session
  pinning. It must survive the same hard filters and quote as every candidate.
  Each target can be activated at most once, even across different triggers.
  """

  @triggers [:safety, :capacity]

  @doc "Checks the trigger names and target membership and requires a primary model."
  @spec validate!(intent :: map()) :: map()
  def validate!(intent) do
    fallbacks = Map.get(intent, :fallbacks, %{})

    unless is_map(fallbacks) and
             Enum.all?(fallbacks, fn {trigger, target} ->
               trigger in @triggers and target in intent.targets
             end) do
      raise ArgumentError,
            "intent #{intent.name}: fallbacks must map safety or capacity to a model in targets"
    end

    if Enum.all?(intent.targets, &(&1 in Map.values(fallbacks))) do
      raise ArgumentError,
            "intent #{intent.name}: fallbacks must leave at least one primary model"
    end

    intent
  end

  @doc "Returns the conditional reserves captured in the routing decision."
  @spec policy(decision :: map()) :: map()
  def policy(decision), do: Map.get(decision.feature_values, :conditional_fallbacks, %{})

  @doc "Lists profile targets available to ordinary ranking, in declared order."
  @spec primary_targets(intent :: map()) :: [map()]
  def primary_targets(intent) do
    primary(intent.targets, Map.get(intent, :fallbacks, %{}))
  end

  @doc "Removes reserved targets from the eligible candidates before ranking."
  @spec primary_candidates(decision :: map()) :: [map()]
  def primary_candidates(decision) do
    primary(decision.candidates, policy(decision))
  end

  defp primary(targets, policy) when map_size(policy) == 0, do: targets
  defp primary(targets, policy), do: Enum.reject(targets, &(&1 in Map.values(policy)))

  @doc "Whether a successful buffered response may be inspected before another potentially billed generation."
  @spec inspect_refusal?(
          decision :: map(),
          key :: map(),
          current_target :: map(),
          usage_permit :: map() | nil
        ) :: boolean()
  def inspect_refusal?(decision, %{budget_usd: nil}, current_target, nil) do
    is_nil(decision.feature_values[:quote]) and
      not is_nil(target(decision, :safety, [%{target: current_target}]))
  end

  # Current budget/quote/host receipts cannot account for two billed
  # generations. A successful refusal must remain within that authorization.
  def inspect_refusal?(_decision, _key, _current_target, _usage_permit), do: false

  @doc "The eligible, unattempted reserve for this trigger; never an unfiltered target."
  @spec target(decision :: map(), trigger :: atom(), attempts :: [map()]) :: map() | nil
  def target(decision, trigger, attempts) do
    target = policy(decision)[trigger]

    if target && target in decision.candidates && not Enum.any?(attempts, &(&1.target == target)),
      do: target
  end
end
