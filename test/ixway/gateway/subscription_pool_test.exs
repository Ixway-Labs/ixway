defmodule Ixway.Gateway.SubscriptionPoolTest do
  use Ixway.DataCase, async: false
  alias Ixway.Accounts.Scope

  alias Ixway.Gateway.{
    Backend,
    CodexAccounts,
    KeyCache,
    Keys,
    Registry,
    Router,
    Subscription,
    SubscriptionPool,
    SubscriptionQuota
  }

  alias Ixway.Operator.GatewayConfig

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)
    user = Ixway.AccountsFixtures.user_fixture()
    id = "pool-owner-" <> Ecto.UUID.generate()

    backend = %{
      id: id,
      provider: :openai,
      dialect: :openai_chat,
      base_url: "https://example.invalid",
      auth: {:bearer, "synthetic-owner-test"},
      models: ["same"],
      subscription: %{"quota" => "optional"},
      ownership_policy: %{"user_id" => user.id, "reserve_percent" => 30, "window" => "weekly"}
    }

    policy = backend.ownership_policy
    backend = Map.delete(backend, :ownership_policy)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [backend],
      aliases: [],
      intents: [],
      subscription_owners: %{id => policy}
    )

    Registry.reload()

    {:ok, owner, _} =
      Keys.create_key(Scope.for_user(user), %{name: id <> "-owner", custody_kind: "personal"})

    {:ok, other, _} = Keys.create_key(%{name: id <> "-other"})

    on_exit(fn ->
      KeyCache.invalidate_key(owner.id)
      KeyCache.invalidate_key(other.id)
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    %{
      backend: Backend.from_config!(backend),
      owner: owner,
      other: other,
      user: user,
      now: System.system_time(:second)
    }
  end

  defp quota(backend, now, used, opts \\ []) do
    window = %{
      "name" => Keyword.get(opts, :name, "weekly"),
      "used_percent" => used,
      "reset_at" => Keyword.get(opts, :reset, now + 600)
    }

    SubscriptionQuota.put(backend.id, Subscription.identity(backend), %{
      "observed_at" => now,
      "source" => "fixture",
      "windows" => [window]
    })
  end

  test "only fresh Codex windows can release reserved capacity" do
    id = Ecto.UUID.generate()
    backend = %{codex_account_id: id}
    now = System.system_time(:second)
    policy = %{"window" => "limiting", "reserve_percent" => 30}
    windows = [%{"used_percent" => 20}, %{"name" => "weekly", "used_percent" => 70}]

    assert SubscriptionPool.allowance(backend) == SubscriptionPool.allowance(%{})

    for {time, revision} <- Enum.with_index([now - 121, now + 600, now], 1) do
      CodexAccounts.put(id, %{
        revision: revision,
        checked_at: time,
        quota: %{"windows" => windows}
      })

      fact = SubscriptionPool.allowance(backend)
      refute SubscriptionPool.above_reserve?(policy, fact, now)
      assert SubscriptionPool.above_reserve?(%{policy | "reserve_percent" => 0}, fact, now)

      if time == now do
        assert fact.remaining == 30
        assert fact.observed_at == now
        assert Enum.map(fact.windows, & &1["name"]) == ["codex_0", "weekly"]
        assert SubscriptionPool.above_reserve?(%{policy | "reserve_percent" => 29}, fact, now)
      else
        assert fact == %{remaining: nil, windows: [], observed_at: nil}
      end
    end

    CodexAccounts.put(id, %{revision: 4, checked_at: now, quota: %{}})
    assert is_nil(SubscriptionPool.allowance(backend).remaining)
  end

  test "malformed ownership cannot bind a reserve to a missing or ordinary connection" do
    pool = %{"type" => "openai:codex", "scope" => "user", "scope_id" => Ecto.UUID.generate()}
    assert SubscriptionPool.metadata!(pool) == pool
    assert_raise ArgumentError, fn -> SubscriptionPool.metadata!(Map.put(pool, "extra", true)) end
    assert_raise ArgumentError, fn -> SubscriptionPool.metadata!(%{}) end
    assert_raise ArgumentError, fn -> SubscriptionPool.owner_policy!("user") end
    assert_raise ArgumentError, fn -> SubscriptionPool.owners!(%{"" => %{}}) end
    assert_raise ArgumentError, fn -> SubscriptionPool.owners!([]) end
    assert SubscriptionPool.owner_policy!(nil) == nil

    assert_raise ArgumentError, ~r/requires a subscription/, fn ->
      SubscriptionPool.validate_owners!(%{"other" => %{}}, [%{id: "other"}])
    end

    target = %{backend: "gone", model: "missing"}
    assert {:error, :subscription_unavailable} = SubscriptionPool.authorize_target(target, nil)

    assert {:error, :subscription_unavailable} =
             SubscriptionPool.authorize_current(%{id: "gone"}, nil)

    assert {:error, :subscription_unavailable} = SubscriptionPool.authorize_model("gone", target)
  end

  test "owner reserve applies to direct routes, excludes strangers, and follows revoked key authority",
       ctx do
    quota(ctx.backend, ctx.now, 70)
    assert :ok = SubscriptionPool.authorize(ctx.backend, ctx.owner.id)

    assert {:error, :subscription_unavailable} =
             SubscriptionPool.authorize(ctx.backend, ctx.other.id)

    assert {:error, _} = Router.route("same", virtual_key_id: ctx.other.id)
    assert {:ok, decision} = Router.route("same", virtual_key_id: ctx.owner.id)
    assert decision.selected.backend == ctx.backend.id
    KeyCache.invalidate_key(ctx.owner.id)

    assert {:error, :subscription_unavailable} =
             SubscriptionPool.authorize(ctx.backend, ctx.owner.id)
  end

  test "unknown quota blocks sharing even when ordinary quota admission is optional", ctx do
    assert {:ok, _} = Subscription.authorize(ctx.backend, :interactive)

    assert {:error, :subscription_unavailable} =
             SubscriptionPool.authorize(ctx.backend, ctx.other.id)

    assert :ok = SubscriptionPool.authorize(ctx.backend, ctx.owner.id)
    quota(ctx.backend, ctx.now, 69)
    assert :ok = SubscriptionPool.authorize(ctx.backend, ctx.other.id)
  end

  test "missing named window, stale measurements and passed resets cannot spend a reserve", ctx do
    quota(ctx.backend, ctx.now, 5, name: "five_hour")
    assert {:error, _} = SubscriptionPool.authorize(ctx.backend, ctx.other.id)
    stale = %{ctx.backend | id: ctx.backend.id <> "-stale"}
    reset = %{ctx.backend | id: ctx.backend.id <> "-reset"}
    config = Application.get_env(:ixway, Ixway.Gateway)
    policy = Registry.subscription_owner(ctx.backend.id)

    config =
      Keyword.put(
        config,
        :backends,
        config[:backends] ++ Enum.map([stale, reset], &Map.from_struct/1)
      )

    config =
      Keyword.put(
        config,
        :subscription_owners,
        Map.merge(config[:subscription_owners], %{stale.id => policy, reset.id => policy})
      )

    Application.put_env(:ixway, Ixway.Gateway, config)
    Registry.reload()
    quota(stale, ctx.now - 121, 5)
    assert {:error, _} = SubscriptionPool.authorize(stale, ctx.other.id)
    quota(reset, ctx.now, 5, reset: ctx.now)
    assert {:error, _} = SubscriptionPool.authorize(reset, ctx.other.id)
  end

  test "service custody is not personal ownership and attribution cannot grant the reserve",
       ctx do
    {:ok, service, _} =
      Keys.create_key(Scope.for_user(ctx.user), %{
        name: "reserve-service",
        custody_kind: "service",
        service_custodian_user_id: ctx.user.id
      })

    on_exit(fn -> KeyCache.invalidate_key(service.id) end)
    quota(ctx.backend, ctx.now, 85)
    assert {:error, _} = SubscriptionPool.authorize(ctx.backend, service.id)

    assert {:error, _} =
             Router.route("same",
               virtual_key_id: ctx.other.id,
               routing_features: %{owner_user_id: ctx.user.id, principal_id: ctx.user.id}
             )
  end

  test "ownership changed during a capacity wait is read from the current topology", ctx do
    config = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :subscription_owners, %{}))
    Registry.reload()
    assert :ok = SubscriptionPool.authorize(ctx.backend, ctx.other.id)
    Application.put_env(:ixway, Ixway.Gateway, config)
    Registry.reload()

    assert {:error, :subscription_unavailable} =
             SubscriptionPool.authorize_current(ctx.backend, ctx.other.id)
  end

  test "one subscription can join multiple same-type pools; mixed types are refused", ctx do
    doc =
      GatewayConfig.editable()
      |> Map.update!("backends", fn rows ->
        Enum.map(
          rows,
          &Map.put(&1, "auth", %{"type" => "bearer", "env" => "IXWAY_SYNTHETIC_POOL_TEST"})
        )
      end)

    pool = %{
      "name" => "ixway/pool-one",
      "capability" => "standard",
      "targets" => [%{"backend" => ctx.backend.id, "model" => "same"}],
      "subscription_pool" => %{
        "type" => "openai:subscription",
        "scope" => "organization",
        "scope_id" => nil
      },
      "strategy" => %{"module" => "Ixway.Gateway.Routing.Pool", "opts" => %{}},
      "mode" => "enforce",
      "pin" => false
    }

    assert {:ok, _} =
             GatewayConfig.validate(
               Map.put(doc, "intents", [pool, %{pool | "name" => "ixway/pool-two"}])
             )

    invalid = put_in(pool, ["subscription_pool", "type"], "ollama:cloud")
    assert {:error, message} = GatewayConfig.validate(Map.put(doc, "intents", [invalid]))
    assert message =~ "members must all be"

    assert {:error, _} =
             GatewayConfig.validate(
               Map.put(doc, "intents", [
                 put_in(pool, ["strategy", "module"], "Ixway.Gateway.Routing.Declared")
               ])
             )
  end
end
