defmodule Ixway.Gateway.Routing.Pool do
  @moduledoc """
  Round robin or greatest remaining subscription fraction over eligible targets.
  Every quota window constrains admission. `window` selects a named window for
  ranking; `limiting` uses the smallest remaining fraction across all windows.
  Unknown quota sorts after known quota and never means 100% remaining.
  Units from different plans are not treated as interchangeable token balances.
  Pins, shadow mode and hard model/capability constraints remain Router-owned.
  """
  @behaviour Ixway.Gateway.Routing.Strategy
  alias Ixway.Gateway.{CodexAccounts, Registry, Subscription, SubscriptionQuota}

  @impl true
  def options do
    [
      %{
        key: :objective,
        label: "Spread by",
        type:
          {:enum, [{"Round robin", "round_robin"}, {"Most quota remaining", "remaining_quota"}]},
        default: "round_robin"
      },
      %{key: :window, label: "Quota window", type: :text, default: "limiting"}
    ]
  end

  @impl true
  def validate_opts(opts) do
    window = Keyword.get(opts, :window, "limiting")

    if Keyword.keys(opts) -- [:objective, :window] == [] and
         Keyword.get(opts, :objective, "round_robin") in ~w(round_robin remaining_quota) and
         is_binary(window) and byte_size(window) in 1..128,
       do: :ok,
       else: {:error, "pool objective must be round_robin or remaining_quota with a window name"}
  end

  @impl true
  def rank(context, candidates, opts) do
    facts = Enum.map(candidates, &fact(&1, context))

    offset =
      SubscriptionQuota.next(context.intent.name, max(1, Enum.count(facts, & &1["available"])))

    rank_facts(facts, candidates, offset, opts)
  end

  @impl true
  def replay(recorded, _context, candidates, opts) do
    features = recorded["feature_values"] || %{}
    rank_facts(features["facts"] || [], candidates, features["offset"] || 0, opts)
  end

  defp fact(target, context) do
    priority = Map.get(context.request, :priority, :interactive)

    fact =
      case Registry.backend(target.backend) do
        {:ok, %{codex_account_id: id}} when is_binary(id) ->
          codex_fact(id, target, context, priority)

        {:ok, %{subscription: config} = backend} when is_map(config) ->
          Subscription.fact(backend, priority)

        _ ->
          %{
            "available" => true,
            "remaining_percent" => nil,
            "windows" => [],
            "source" => "not_subscription"
          }
      end

    Map.put(fact, "target", %{"backend" => target.backend, "model" => target.model})
  end

  defp codex_fact(id, target, context, priority) do
    available =
      match?(
        {:ok, _, _},
        CodexAccounts.authorize(id, context.virtual_key_id, target.model, priority)
      )

    account = CodexAccounts.get(id)
    windows = if account, do: Map.get(account.quota, "windows", []), else: []

    windows =
      windows
      |> Enum.with_index()
      |> Enum.map(fn {w, index} -> Map.put_new(w, "name", "codex_#{index}") end)

    %{
      "available" => available,
      "remaining_percent" =>
        if(available, do: 100 - Enum.max(Enum.map(windows, & &1["used_percent"]))),
      "windows" => windows,
      "source" => "codex_usage",
      "observed_at" => account && account.checked_at
    }
  end

  defp rank_facts(facts, candidates, offset, opts) do
    by_key = Map.new(candidates, &{{&1.backend, &1.model}, &1})
    keys = Enum.map(facts, &{&1["target"]["backend"], &1["target"]["model"]})

    if length(facts) == length(candidates) and MapSet.new(keys) == MapSet.new(Map.keys(by_key)) do
      objective = Keyword.get(opts, :objective, "round_robin")
      {available, unavailable} = Enum.split_with(facts, & &1["available"])
      {first, last} = Enum.split(available, rem(offset, max(1, length(available))))

      scores = Enum.sort_by(last ++ first ++ unavailable, &score(&1, objective, opts))

      ranked = Enum.map(scores, &by_key[{&1["target"]["backend"], &1["target"]["model"]}])

      {:ranked, ranked,
       %{
         strategy: "pool",
         version: 1,
         feature_values: %{facts: facts, offset: offset},
         scores: scores,
         verdict: objective,
         fallback: nil
       }}
    else
      :fallback
    end
  end

  defp score(fact, objective, opts) do
    remaining = remaining(fact, Keyword.get(opts, :window, "limiting"))

    {not fact["available"], objective == "remaining_quota" and is_nil(remaining),
     if(objective == "remaining_quota" and is_number(remaining), do: -remaining, else: 0)}
  end

  defp remaining(fact, "limiting"), do: fact["remaining_percent"]

  defp remaining(fact, name) do
    case Enum.find(fact["windows"], &(&1["name"] == name)) do
      nil -> nil
      window -> if is_number(fact["remaining_percent"]), do: 100 - window["used_percent"]
    end
  end
end
