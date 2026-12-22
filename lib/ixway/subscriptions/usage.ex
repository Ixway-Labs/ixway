defmodule Ixway.Subscriptions.Usage do
  @moduledoc """
  Version 1 key-scoped subscription usage, from local quota projections only.

  Membership follows credential, deployment and explicit profile authority, not
  quota admission, cooldown, reserve, balance, strategy ranking or session pins.
  Exhaustion therefore never improves the denominator. Unknown/reset/stale
  measurements are null; cached reads never move the provider observation clock.

  Generic connections declare a shared `owner_id` when multiple backends consume
  one allowance, and `pool_id` to separate independently routed groups. Defaults
  identify one connection as one owner. Public IDs hash these stable identities,
  never credentials, credential fingerprints or operator/account labels.
  """

  alias Ixway.Codex.Contract

  alias Ixway.Gateway.{
    Backend,
    CodexAccounts,
    ProfileAccess,
    Registry,
    Router,
    Subscription,
    SubscriptionPool,
    SubscriptionQuota
  }

  @doc "Returns local subscription usage limited to the pools and models the key can select."
  @spec snapshot(key :: map(), now :: integer()) ::
          {:ok, map()} | {:error, :usage_too_large | :usage_changed}
  def snapshot(key, now \\ System.system_time(:second)) do
    topology = Registry.snapshot()
    grants = codex_grants()

    pools =
      key
      |> targets()
      |> Enum.group_by(& &1.backend)
      |> Enum.flat_map(fn {id, targets} -> owner(id, Enum.map(targets, & &1.model)) end)
      |> Enum.group_by(& &1.pool)
      |> Enum.map(fn {identity, owners} -> pool(identity, owners, now) end)
      |> Enum.sort_by(&{&1["provider"], &1["subscription_type"], &1["plan"], &1["id"]})

    body = %{"schema_version" => 1, "data" => pools}

    cond do
      topology != Registry.snapshot() or grants != codex_grants() ->
        {:error, :usage_changed}

      length(pools) > 100 or not Enum.all?(pools, &bounded_pool?/1) or
          byte_size(Jason.encode!(body)) > 1_048_576 ->
        {:error, :usage_too_large}

      true ->
        {:ok, body}
    end
  end

  defp codex_grants do
    for %{codex_account_id: id} <- Registry.backends(), is_binary(id), into: %{} do
      account = CodexAccounts.get(id)
      {id, if(account, do: Map.take(account, [:revision, :state, :policy]))}
    end
  end

  defp targets(%{allowed_intents: allowed} = key) when is_list(allowed) do
    for intent <- Registry.intents(),
        intent.name in allowed,
        ProfileAccess.authorize(key, %{intent: intent}) == :ok,
        target <- SubscriptionPool.shared_targets(intent),
        constraints = %{
          capability: intent.capability,
          residency: intent.residency,
          max_cost_per_mtok: intent.max_cost_per_mtok,
          required_capabilities: []
        },
        is_nil(Router.intent_exclusion(target, constraints)),
        reachable?(target, key),
        do: target
  end

  defp targets(key) do
    for backend <- Registry.backends(),
        model <- Backend.served_models(backend),
        target = %{backend: backend.id, model: model},
        reachable?(target, key),
        do: target
  end

  defp reachable?(target, key) do
    with :ok <- ProfileAccess.authorize_target(target, key),
         {:ok, backend} <- Registry.backend(target.backend),
         nil <- Router.deployment_exclusion(backend, target, %{}) do
      case backend do
        %{codex_account_id: id} when is_binary(id) ->
          CodexAccounts.discoverable?(id, key.id, target.model)

        %{subscription: config} when is_map(config) ->
          not config["paused"] and Backend.auth_configured?(backend, target.model)

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  defp owner(id, models) do
    case Registry.backend(id) do
      {:ok, backend} -> backend_owner(backend, models)
      :error -> []
    end
  end

  defp backend_owner(backend, models) do
    case backend do
      %{codex_account_id: account_id} when is_binary(account_id) ->
        account =
          CodexAccounts.get(account_id) ||
            %{quota: %{}, policy: %{}, checked_at: nil, deadline: 0}

        plan = Contract.safe_plan(account.quota["plan_type"])

        [
          %{
            pool: {"openai", "codex", plan, Map.get(account.policy, "pool_id", "default")},
            id: {"openai", "codex", account_id},
            label: "Codex " <> String.capitalize(plan),
            observed: account.checked_at,
            current: account.deadline > System.monotonic_time(:millisecond),
            windows: windows(account.quota, models, :codex)
          }
        ]

      %{subscription: config} ->
        quota = SubscriptionQuota.lookup(backend.id, Subscription.identity(backend)) || %{}
        provider = to_string(Backend.logical_provider(backend) || "unknown")

        [
          %{
            pool: {provider, config["subscription_type"], config["plan"], config["pool_id"]},
            id: {provider, config["subscription_type"], config["owner_id"] || backend.id},
            label: config["label"] || "#{config["subscription_type"]} #{config["plan"]}",
            observed: quota["observed_at"],
            current: true,
            windows: windows(quota, models, :generic)
          }
        ]
    end
  end

  defp windows(quota, models, kind) do
    quota
    |> Map.get("windows", [])
    |> Enum.flat_map(fn w ->
      duration = if kind == :codex, do: w["limit_window_seconds"], else: w["duration_seconds"]
      # Older Codex rows flattened model-specific windows into the same list.
      # Without bucket metadata, even an apparently ordinary 5h window cannot
      # prove that its capacity is account-wide. The next provider read heals it.
      bucket = w["bucket"] || if(kind == :generic, do: w["name"])
      scope = w["models"] || if(kind == :codex and bucket != "all-models", do: [bucket])

      if visible_window?(duration, bucket, scope, models) do
        [
          %{
            id: opaque("window", {bucket, duration}),
            label: window_label(bucket, duration),
            duration: duration,
            used: w["used_percent"],
            reset: w["reset_at"]
          }
        ]
      else
        []
      end
    end)
  end

  defp visible_window?(duration, bucket, scope, models),
    do:
      is_integer(duration) and duration in 1..31_622_400 and Subscription.text?(bucket, 128) and
        visible_scope?(scope, models)

  defp visible_scope?(nil, _), do: true
  defp visible_scope?(scope, models), do: Enum.any?(scope, &(&1 in models))

  defp window_label(bucket, duration) do
    name = if Subscription.text?(bucket, 50), do: bucket, else: "Quota bucket"
    "#{name} · #{duration}s"
  end

  defp pool({provider, product, plan, _group} = identity, owners, now) do
    # Merge aliases per owner/window, taking the latest provider observation.
    owners = Enum.group_by(owners, & &1.id)
    windows = for {_id, aliases} <- owners, owner <- aliases, w <- owner.windows, do: w
    descriptors = windows |> Enum.uniq_by(& &1.id) |> Enum.sort_by(& &1.id)

    %{
      "id" => opaque("pool", identity),
      "provider" => provider,
      "subscription_type" => product,
      "plan" => plan,
      "label" => pool_label(owners),
      "account_count" => map_size(owners),
      "windows" =>
        Enum.map(descriptors, fn descriptor ->
          %{
            "id" => descriptor.id,
            "label" => descriptor.label,
            "duration_seconds" => descriptor.duration,
            "accounts" =>
              owners
              |> Enum.map(fn {id, aliases} -> reading(id, aliases, descriptor.id, now) end)
              |> Enum.sort_by(& &1["id"])
          }
        end)
    }
  end

  defp pool_label(owners) do
    owners
    |> Map.values()
    |> List.flatten()
    |> Enum.map(& &1.label)
    |> Enum.sort()
    |> hd()
    |> then(fn label ->
      if Subscription.text?(label, 80), do: label, else: "Subscription allowance"
    end)
  end

  defp reading(id, aliases, window_id, now) do
    newest = aliases |> Enum.map(&(&1.observed || 0)) |> Enum.max()

    observations =
      for owner <- aliases,
          (owner.observed || 0) == newest,
          w <- owner.windows,
          w.id == window_id,
          do: {owner, w}

    # Tied, conflicting feeds are unknown rather than selected by alias order.
    observations =
      Enum.uniq_by(observations, fn {owner, w} -> {owner.current, w.used, w.reset} end)

    reading =
      case observations do
        [{owner, w}] ->
          measured_reading(owner, w, now)

        _ ->
          %{
            "remaining_percent" => nil,
            "observed_at" => nil,
            "expires_at" => nil,
            "resets_at" => nil
          }
      end

    Map.put(reading, "id", opaque("owner", id))
  end

  defp measured_reading(owner, w, now) do
    observed = owner.observed

    %{
      "remaining_percent" => if(current?(owner, w, now), do: 100 - w.used),
      "observed_at" => iso(observed),
      "expires_at" => iso(expiry(observed)),
      "resets_at" => iso(w.reset)
    }
  end

  defp expiry(observed) when is_integer(observed), do: observed + 120
  defp expiry(_), do: nil

  defp current?(owner, w, now),
    do:
      fresh?(owner, now) and (is_nil(w.reset) or w.reset > now) and is_number(w.used) and
        w.used >= 0 and w.used <= 100

  defp fresh?(owner, now),
    do:
      owner.current and is_integer(owner.observed) and owner.observed <= now and
        owner.observed + 120 > now

  defp bounded_pool?(pool), do: pool["account_count"] <= 1_000 and length(pool["windows"]) <= 32

  defp opaque(domain, value),
    do:
      domain <>
        "-" <>
        (:crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
         |> Base.url_encode64(padding: false))

  defp iso(time) when is_integer(time) do
    case DateTime.from_unix(time) do
      {:ok, date} -> DateTime.to_iso8601(date)
      _ -> nil
    end
  end

  defp iso(_), do: nil
end
