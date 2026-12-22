defmodule Ixway.Fleet.SubscriptionPools do
  @moduledoc """
  Traffic destinations grouped by explicit subscription pool profiles. Health
  totals remain over physical backends. Overlapping pools show the same member
  activity; these are not disjoint traffic-attributed totals. Quota averages
  count independent allowance identities once, disclose coverage, and compare
  plan fractions rather than adding percentages or inventing missing capacity.
  """
  alias Ixway.Gateway.{Registry, SubscriptionPool}

  @doc "Groups traffic destinations by the explicit subscription pools in routing profiles."
  @spec destinations(backends :: [map()], intents :: [map()]) :: [map()]
  def destinations(backends, intents \\ Registry.intents()) do
    pools =
      for %{subscription_pool: %{} = metadata} = intent <- intents do
        ids = MapSet.new(intent.targets, & &1.backend)

        members =
          backends |> Enum.filter(&MapSet.member?(ids, &1.id)) |> Enum.map(&member_details/1)

        pool(intent, metadata, members)
      end

    pooled = MapSet.new(for pool <- pools, member <- pool.members, do: member.id)
    pools ++ Enum.reject(backends, &MapSet.member?(pooled, &1.id))
  end

  @doc "Derives a stable URL-safe identifier from a subscription pool name."
  @spec id(name :: String.t()) :: String.t()
  def id(name), do: "pool-" <> Base.url_encode64(:crypto.hash(:sha256, name), padding: false)

  defp pool(intent, metadata, members) do
    quotas =
      members
      |> Enum.group_by(&owner_identity/1)
      |> Enum.map(fn {_id, aliases} ->
        aliases |> Enum.map(&allowance/1) |> conservative_remaining()
      end)

    readings = Enum.filter(quotas, &is_number/1)
    kinds = Enum.uniq(Enum.map(members, & &1.kind))
    id = id(intent.name)

    %{
      id: id,
      label: intent.display_name || intent.name,
      profile: intent.name,
      pool: metadata,
      members: members,
      engine: account_count(length(quotas)),
      provider: metadata["type"],
      kind: if(length(kinds) == 1, do: hd(kinds), else: :unknown),
      in_flight: total(members, :in_flight),
      queued: members |> Enum.uniq_by(& &1.resource_key) |> total(:queued),
      parallel: total(members, :parallel),
      resource_key: id,
      lifecycle: :pool,
      traffic: aggregate_traffic(Enum.map(members, & &1.traffic)),
      remaining: if(readings != [], do: Enum.sum(readings) / length(readings)),
      quota_known: length(readings),
      quota_total: length(quotas)
    }
  end

  defp account_count(1), do: "1 account"
  defp account_count(count), do: "#{count} accounts"

  defp member_details(member) do
    case Registry.backend(member.id) do
      {:ok, backend} ->
        quota = SubscriptionPool.allowance(backend)

        Map.merge(member, %{
          label: backend.label || backend.id,
          remaining: quota.remaining,
          quota_observed_at: quota.observed_at,
          quota_windows: quota.windows,
          subscription_owner: Registry.subscription_owner(member.id)
        })

      _ ->
        Map.merge(member, %{
          label: member.id,
          remaining: nil,
          quota_observed_at: nil,
          quota_windows: [],
          subscription_owner: nil
        })
    end
  end

  defp owner_identity(member) do
    case Registry.backend(member.id) do
      {:ok, %{codex_account_id: id}} when is_binary(id) ->
        {:codex, id}

      {:ok, %{subscription: config} = b} when is_map(config) ->
        {SubscriptionPool.type(b), config["owner_id"] || b.id}

      _ ->
        member.id
    end
  end

  defp allowance(member) do
    case Registry.backend(member.id) do
      {:ok, backend} -> SubscriptionPool.allowance(backend).remaining
      _ -> nil
    end
  end

  defp conservative_remaining(values) do
    if Enum.all?(values, &is_number/1), do: Enum.min(values)
  end

  defp total(rows, field) do
    if Enum.all?(rows, &is_number(&1[field])), do: Enum.sum(Enum.map(rows, & &1[field]))
  end

  @doc false
  @spec aggregate_traffic(rows :: [map() | nil]) :: map() | nil
  def aggregate_traffic(rows) do
    case Enum.reject(rows, &is_nil/1) do
      [] ->
        nil

      [first | rest] ->
        Enum.reduce(rest, first, &merge_traffic/2)
        |> then(fn total ->
          Map.merge(total, %{
            ttft_ms: mean(total.ttft_sum, total.ttft_samples),
            duration_ms: mean(total.duration_sum, total.duration_samples)
          })
        end)
    end
  end

  defp merge_traffic(row, acc) do
    Map.merge(acc, row, fn
      :series, a, b -> Enum.zip_with(a, b, &+/2)
      :error_series, _a, _b -> []
      :recent, a, b -> a or b
      key, a, b when key in [:cost, :estimated_cost_usd] -> Decimal.add(a, b)
      _key, a, b when is_number(a) and is_number(b) -> a + b
      _key, _a, _b -> nil
    end)
  end

  defp mean(_sum, 0), do: nil
  defp mean(sum, count), do: sum / count
end
