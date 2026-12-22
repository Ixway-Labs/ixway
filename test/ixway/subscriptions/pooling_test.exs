defmodule Ixway.Subscriptions.PoolingTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Backend, Registry, Subscription, SubscriptionQuota}
  alias Ixway.Gateway.Routing.Pool
  alias Ixway.Subscriptions

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    prefix = Ecto.UUID.generate()

    backends =
      for index <- 1..3,
          do: %{
            id: "#{prefix}-#{index}",
            provider: :openai,
            dialect: :openai_chat,
            base_url: "https://example.invalid",
            models: ["same"],
            auth: {:bearer, "synthetic-#{index}"},
            subscription: %{}
          }

    Application.put_env(:ixway, Ixway.Gateway, backends: backends, aliases: [], intents: [])
    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{backends: Enum.map(backends, &Backend.from_config!/1), now: System.system_time(:second)}
  end

  defp observation(now, primary, weekly),
    do: %{
      "observed_at" => now,
      "source" => "test_provider",
      "windows" => [
        %{"name" => "five_hour", "used_percent" => primary, "reset_at" => now + 300},
        %{"name" => "weekly", "used_percent" => weekly, "reset_at" => now + 900}
      ]
    }

  defp context,
    do: %{
      intent: %{name: Ecto.UUID.generate()},
      request: %{priority: :interactive},
      virtual_key_id: "key"
    }

  defp targets(backends), do: Enum.map(backends, &%{backend: &1.id, model: "same"})

  test "planning cost edits retain existing denied observations and credential cooldowns", %{
    backends: [backend | _]
  } do
    base = %{backend | subscription: Map.put(backend.subscription, "quota", "optional")}
    auth = Backend.resolve_auth(base)

    identity =
      {base, auth}
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    assert Subscription.identity(base) == identity

    priced = %{
      base
      | subscription:
          Map.merge(base.subscription, %{
            "marginal_usd_per_request" => 1,
            "scarcity_usd_per_request" => 2
          })
    }

    assert Subscription.identity(priced) == identity
    refute Subscription.identity(priced, {:bearer, "rotated-test-key"}) == identity
    now = System.system_time(:second)

    accepted = %{
      "allowed" => true,
      "observed_at" => now,
      "source" => "test",
      "windows" => [%{"name" => "w", "used_percent" => 50, "reset_at" => nil}]
    }

    assert :ok = SubscriptionQuota.put(base.id, identity, %{accepted | "allowed" => false})
    assert {:error, :subscription_unavailable} = Subscription.authorize(priced, :interactive)
    assert :ok = SubscriptionQuota.put(base.id, identity, accepted)
    assert {:ok, _} = Subscription.authorize(priced, :interactive)
    SubscriptionQuota.block(base.id, identity, 429)
    assert {:error, :subscription_unavailable} = Subscription.authorize(priced, :interactive)
  end

  test "most remaining ranks the limiting window; named selection cannot bypass exhausted windows",
       %{backends: [a, b, c], now: now} do
    assert {:ok, _} = Subscriptions.observe(a.id, observation(now, 10, 90))
    assert {:ok, _} = Subscriptions.observe(b.id, observation(now, 40, 40))
    assert {:ok, _} = Subscriptions.observe(c.id, observation(now, 0, 100))
    candidates = targets([a, b, c])
    ctx = context()

    assert {:ranked, [best, _, last], recorded} =
             Pool.rank(ctx, candidates, objective: "remaining_quota")

    assert best.backend == b.id
    assert last.backend == c.id
    json = recorded |> Jason.encode!() |> Jason.decode!()

    assert {:ranked, [^best, _, ^last], _} =
             Pool.replay(json, ctx, candidates, objective: "remaining_quota")

    assert {:ranked, [named, _, ^last], _} =
             Pool.rank(ctx, candidates, objective: "remaining_quota", window: "five_hour")

    assert named.backend == a.id
    assert {:error, :subscription_unavailable} = Subscription.authorize(c, :interactive)
    assert {:error, :subscription_unavailable} = Subscription.authorize(a, :batch)
    assert {:ok, _} = Subscription.authorize(b, :batch)
  end

  test "round robin rotates concurrent calls evenly and leaves unknown required quota unavailable",
       %{backends: backends, now: now} do
    for b <- backends, do: assert({:ok, _} = Subscriptions.observe(b.id, observation(now, 1, 2)))
    ctx = context()
    candidates = targets(backends)

    # The minute prune drops turn counters for intents absent from the
    # registry, as this generated one is; a reset mid-loop skews the rotation.
    # Ranking reads ETS only, so holding the owner's mailbox is safe.
    :ok = :sys.suspend(SubscriptionQuota)

    counts =
      try do
        1..90
        |> Task.async_stream(fn _ ->
          {:ranked, [first | _], _} = Pool.rank(ctx, candidates, objective: "round_robin")
          first.backend
        end)
        |> Enum.map(fn {:ok, value} -> value end)
        |> Enum.frequencies()
      after
        :sys.resume(SubscriptionQuota)
      end

    assert Enum.sort(Map.values(counts)) == [30, 30, 30]
    other = %{hd(backends) | id: "unknown"}
    assert {:error, :subscription_unavailable} = Subscription.authorize(other, :interactive)

    assert {:ok, _} =
             Subscription.authorize(
               %{other | subscription: Map.put(other.subscription, "quota", "optional")},
               :interactive
             )
  end

  test "stale, reset, paused and rotated credentials cannot use old observations", %{
    backends: [a | _],
    now: now
  } do
    quota = observation(now, 1, 2)
    assert {:ok, _} = Subscriptions.observe(a.id, quota)
    assert {:error, :stale_observation} = Subscriptions.observe(a.id, quota)
    assert {:ok, _} = Subscription.authorize(a, :interactive)
    refute inspect(Subscriptions.list()) =~ "synthetic-1"
    changed = %{a | auth: {:bearer, "rotated-synthetic"}}
    assert {:error, _} = Subscription.authorize(changed, :interactive)

    assert {:error, _} =
             Subscriptions.observe(a.id, %{quota | "observed_at" => now + 1}, "wrong-identity")

    assert {:error, _} =
             Subscription.authorize(
               %{a | subscription: Map.put(a.subscription, "paused", true)},
               :interactive
             )

    stale = %{quota | "observed_at" => now - 121}
    SubscriptionQuota.put(a.id, Subscription.identity(a), stale)
    # Older observations cannot displace the cache's latest provider observation.
    assert {:ok, _} = Subscription.authorize(a, :interactive)
    id = "reset-test-" <> a.id
    reset_backend = %{a | id: id}
    reset_quota = put_in(quota, ["windows", Access.at(0), "reset_at"], now)
    SubscriptionQuota.put(id, Subscription.identity(reset_backend), reset_quota)
    assert {:error, _} = Subscription.authorize(reset_backend, :interactive)
    stale_backend = %{a | id: "stale-" <> a.id}
    SubscriptionQuota.put(stale_backend.id, Subscription.identity(stale_backend), stale)
    assert {:error, _} = Subscription.authorize(stale_backend, :interactive)
  end

  test "optional unknown windows cannot bypass another current limit or provider denial", %{
    backends: [a | _],
    now: now
  } do
    optional = %{a | subscription: Map.put(a.subscription, "quota", "optional")}

    for {weekly, allowed, priority, expected} <- [
          {100, true, :interactive, :error},
          {85, true, :batch, :error},
          {10, false, :interactive, :error},
          {10, true, :interactive, :ok}
        ] do
      backend = %{optional | id: Ecto.UUID.generate()}

      quota =
        observation(now, 100, weekly)
        |> Map.put("allowed", allowed)
        |> put_in(["windows", Access.at(0), "reset_at"], now)

      SubscriptionQuota.put(backend.id, Subscription.identity(backend), quota)
      assert elem(Subscription.authorize(backend, priority), 0) == expected
    end
  end

  test "failures survive projection and fresh observations during the cooldown", %{
    backends: [a | _],
    now: now
  } do
    assert {:ok, _} = Subscriptions.observe(a.id, observation(now - 1, 2, 3))
    identity = Subscription.identity(a)
    assert :ok = SubscriptionQuota.block(a.id, identity, 429)
    assert :ok = Subscriptions.persist_block({a.id, identity, now + 60})
    assert {:ok, _} = Subscriptions.observe(a.id, observation(now, 1, 2))
    assert :ok = Subscriptions.warm()
    assert {:error, _} = Subscription.authorize(a, :interactive)
    SubscriptionQuota.restore_block({a.id, identity, now - 1})
    assert SubscriptionQuota.blocked?(a.id, identity)
  end

  test "Codex OAuth and API-key subscriptions share ranking while retaining account key scope", %{
    backends: [api | _],
    now: now
  } do
    alias Ixway.Gateway.CodexAccounts
    id = Ecto.UUID.generate()
    codex = %{id: "codex-" <> id, codex_account_id: id, provider: :openai_codex, models: ["same"]}
    config = Application.fetch_env!(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.update!(config, :backends, &[codex | &1]))
    Registry.reload()

    CodexAccounts.put(id, %{
      revision: 1,
      state: "active",
      token_expires_at: now + 3600,
      access_token: "synthetic-codex-access",
      provider_account_id: id,
      checked_at: now,
      policy: %{"key_ids" => ["key"], "models" => ["same"], "foreground_reserve_percent" => 20},
      quota: %{"allowed" => true, "windows" => [%{"used_percent" => 5, "reset_at" => now + 300}]}
    })

    assert {:ok, _} = Subscriptions.observe(api.id, observation(now, 40, 50))
    candidates = targets([api, codex])
    ctx = context()
    assert {:ranked, [first | _], _} = Pool.rank(ctx, candidates, objective: "remaining_quota")
    assert first.backend == codex.id

    assert {:ranked, [scoped | _], _} =
             Pool.rank(%{ctx | virtual_key_id: "unlisted"}, candidates,
               objective: "remaining_quota"
             )

    assert scoped.backend == api.id
  end

  test "configuration refuses ambiguous credential pools and unsafe quota endpoints", %{
    backends: [a | _]
  } do
    assert_raise ArgumentError, fn ->
      Backend.from_config!(%{
        id: "bad",
        provider: :openai,
        auth: :client_passthrough,
        subscription: %{}
      })
    end

    assert_raise ArgumentError, fn ->
      Subscription.validate!(%{"adapter" => "json", "quota_path" => "//elsewhere/quota"})
    end

    assert {:error, _} =
             Subscriptions.Poller.endpoint(%{
               a
               | subscription: Map.put(a.subscription, "adapter", "zai")
             })

    zai = %{
      a
      | base_url: "https://api.z.ai/api/coding/paas/v4",
        subscription: Map.put(a.subscription, "adapter", "zai")
    }

    assert {:ok, "https://api.z.ai/api/monitor/usage/quota/limit"} =
             Subscriptions.Poller.endpoint(zai)
  end
end
