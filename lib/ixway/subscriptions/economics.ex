defmodule Ixway.Subscriptions.Economics do
  @moduledoc """
  Off-path planning facts for keyed subscriptions. A declared request cost can
  rank work in an Economic profile. Forecasts use provider-declared refills and
  preserve other windows and reserves. Dispatch still reads the observed quota.
  """
  alias Ixway.Gateway.{Registry, Subscription, SubscriptionPool, SubscriptionQuota}

  @doc "Returns known reset instants for a priced connection with a fresh observation."
  @spec boundaries(map()) :: [integer()]
  def boundaries(%{subscription: %{"marginal_usd_per_request" => cost}} = backend)
      when is_number(cost) do
    snapshot = observation(backend, Subscription.identity(backend), System.system_time(:second))

    for window <- (snapshot || %{})["windows"] || [],
        is_integer(window["reset_at"]),
        do: window["reset_at"]
  end

  def boundaries(_backend), do: []

  @doc "Projects quota and marginal cost at the planning instant, keeping undeclared costs unknown."
  @spec snapshot(map(), integer()) :: map()
  def snapshot(%{subscription: %{"marginal_usd_per_request" => cost} = config} = backend, at)
      when is_number(cost) do
    now = System.system_time(:second)
    identity = Subscription.identity(backend)
    observed = observation(backend, identity, now)
    {quota, forecast, uncertain} = project(observed, at, now)
    blocked = uncertain or config["paused"] or SubscriptionQuota.blocked?(backend.id, identity)
    interactive = Subscription.quota_fact(quota, config, :interactive, at, blocked)
    batch = Subscription.quota_fact(quota, config, :batch, at, blocked)
    policy = Registry.subscription_owner(backend.id)
    # The shared plan has no authenticated personal key to claim an owner's reserve.
    shareable =
      SubscriptionPool.above_reserve?(
        policy,
        %{remaining: interactive["remaining_percent"], windows: interactive["windows"]},
        at
      )

    scarcity = config["scarcity_usd_per_request"] || 0
    windows = (observed || %{})["windows"] || []

    %{
      "subscription_backend" => backend.id,
      "subscription_revision" =>
        revision(
          {identity, cost, scarcity},
          observed,
          {blocked, forecast, interactive["available"], batch["available"]},
          policy
        ),
      "account_available" => shareable and interactive["available"],
      "batch_account_available" => shareable and batch["available"],
      "account_reset_at" =>
        windows
        |> Enum.map(& &1["reset_at"])
        |> Enum.filter(&is_integer/1)
        |> Enum.min(fn -> nil end),
      "quota_forecast" => forecast,
      "request_cost_usd" => request_cost(cost, scarcity, interactive["remaining_percent"]),
      "cost_basis" => "declared_subscription_marginal_and_opportunity_cost"
    }
  end

  def snapshot(backend, _at),
    do: %{"subscription_backend" => backend.id, "request_cost_usd" => nil}

  defp observation(backend, identity, now) do
    quota = SubscriptionQuota.lookup(backend.id, identity)
    if Subscription.fresh?(quota, now), do: quota
  end

  defp project(nil, _at, _now), do: {nil, false, false}
  defp project(quota, at, now) when at <= now, do: {quota, false, false}

  defp project(quota, at, now) do
    {elapsed, later} =
      Enum.split_with(quota["windows"], &(is_integer(&1["reset_at"]) and &1["reset_at"] <= at))

    cond do
      elapsed == [] ->
        {quota, false, false}

      Enum.all?(elapsed, &(&1["refill_on_reset"] == true and &1["reset_at"] > now)) ->
        refilled = Enum.map(elapsed, &Map.merge(&1, %{"used_percent" => 0, "reset_at" => nil}))
        {Map.put(quota, "windows", refilled ++ later), true, false}

      true ->
        {nil, false, true}
    end
  end

  defp request_cost(cost, scarcity, _remaining) when scarcity == 0, do: cost

  defp request_cost(cost, scarcity, remaining) when is_number(remaining),
    do: cost + scarcity * (100 - remaining) / 100

  defp request_cost(_cost, _scarcity, _remaining), do: nil

  defp revision(identity, quota, availability, policy) do
    {identity, quota, availability, policy}
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
