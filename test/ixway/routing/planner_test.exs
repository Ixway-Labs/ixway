defmodule Ixway.Routing.PlannerTest do
  use Ixway.DataCase, async: false
  alias Ixway.Batches.{Batch, Item}
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Gateway.Routing.{Economic, PlanCache}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.{PriceRow, Table}
  alias Ixway.Routing.{Plan, Planner}

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "plan-cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://127.0.0.1:1",
          auth: :none,
          models: ["plan-model"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      intents: [
        %{
          name: "ixway/economy",
          capability: :standard,
          targets: [%{backend: "plan-cloud", model: "plan-model"}],
          strategy: {Economic, []},
          mode: :enforce,
          pin: false
        }
      ]
    )

    Registry.reload()
    Table.refresh()

    Settings.put("routing.profiles", %{
      "plan-cloud/plan-model" => %{
        "ttft_ms" => 100,
        "output_tps" => 100,
        "source_ref" => "declared/test"
      }
    })

    on_exit(fn ->
      SettingsCache.delete("routing.profiles")
      SettingsCache.delete("routing.batches_enabled")
      SettingsCache.delete("routing.batch_scheduling")
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
      PlanCache.reset()
    end)

    :ok
  end

  test "durable plans split at a tariff boundary, include backlog and survive cache loss" do
    now = DateTime.utc_now(:second)
    change = DateTime.add(now, 120)

    for usage <- ["input", "output"],
        {left, right, rate} <- [{now, change, "10"}, {change, nil, "2"}] do
      Repo.insert!(%PriceRow{
        pattern: "plan-model",
        usage_type: usage,
        backend_id: "plan-cloud",
        effective_from: left,
        effective_to: right,
        usd_per_million: Decimal.new(rate),
        provenance: "negotiated",
        source_ref: "contract/test"
      })
    end

    Table.refresh()
    {:ok, key, _} = Keys.create_key(%{name: "planner-backlog"})

    batch =
      Repo.insert!(%Batch{
        key_id: key.id,
        idempotency_key: "pending",
        digest: "test",
        expires_at: DateTime.add(now, 600)
      })

    Repo.insert!(%Item{
      batch_id: batch.id,
      custom_id: "one",
      requested_model: "ixway/economy",
      position: 0
    })

    # Consume notifications before explicit publication, as a production worker does.
    :sys.get_state(Planner)
    assert [{:ok, row}] = Planner.rebuild(now)
    assert [peak, off_peak] = row.document["segments"]
    assert peak["valid_until"] == DateTime.to_unix(change)
    assert hd(peak["facts"])["input_per_mtok"] == 10.0
    assert hd(off_peak["facts"])["input_per_mtok"] == 2.0
    assert hd(peak["facts"])["pending_batch_requests"] == 1
    assert hd(peak["facts"])["batch_queue_wait_ms"] > hd(peak["facts"])["queue_wait_ms"]
    PlanCache.reset()
    assert :ok = Planner.refresh()
    assert {:ok, restored} = PlanCache.get("ixway/economy")
    assert restored["generation"] == peak["generation"]
    assert Repo.aggregate(Plan, :count) == 1

    # Removing a price cannot reload yesterday's still-unexpired artifact.
    Repo.delete_all(from p in PriceRow, where: p.pattern == "plan-model")
    Table.refresh()
    :ok = Planner.refresh()
    assert :error = PlanCache.get("ixway/economy")
  end

  test "no price history produces no economic artifact" do
    assert [{:error, {"ixway/economy", :incomplete_facts}}] = Planner.rebuild()
    assert :error = PlanCache.get("ixway/economy")
  end

  test "subscription allowance resets produce durable batch windows without an API price" do
    alias Ixway.Batches.Scheduler
    alias Ixway.Codex.Accounts
    alias Ixway.CodexAccountFixture
    now = DateTime.utc_now(:second)
    unix = DateTime.to_unix(now)
    key_id = Ecto.UUID.generate()
    attrs = CodexAccountFixture.attrs(Ecto.UUID.generate(), key_id, unix + 3600)
    {:ok, account} = Accounts.import(attrs)
    {:ok, account} = Accounts.sync(account.id, CodexAccountFixture)
    reset = hd(account.quota["windows"])["reset_at"]
    backend = "codex-" <> account.id

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: backend,
          codex_account_id: account.id,
          provider: :openai_codex,
          models: ["gpt-test"]
        }
      ],
      aliases: [],
      baseline: nil,
      intents: [
        %{
          name: "ixway/codex-batch",
          capability: :standard,
          targets: [%{backend: backend, model: "gpt-test"}],
          strategy: {Economic, []},
          mode: :enforce,
          pin: false
        }
      ]
    )

    Registry.reload()

    Settings.put("routing.profiles", %{
      (backend <> "/gpt-test") => %{
        "ttft_ms" => 100,
        "output_tps" => 100,
        "source_ref" => "declared/test"
      }
    })

    :sys.get_state(Planner)
    assert [{:ok, row}] = Planner.rebuild(now)
    assert [current, future] = row.document["segments"]
    assert current["valid_until"] == reset
    assert hd(current["facts"])["quota_used_percent"] == 85
    refute hd(current["facts"])["batch_account_available"]
    assert hd(future["facts"])["quota_forecast"]
    assert hd(future["facts"])["request_cost_usd"] == 0
    refute Jason.encode!(row.document) =~ "synthetic-refresh"
    plans = Enum.map(row.document["segments"], &{:ok, &1})
    placement = Scheduler.choose(plans, 100, 100, unix, unix + 600, [], %{})
    assert placement["start"] == reset
    assert placement["reason"] == "future_window"

    assert hd(placement["price_rows"])["cost_basis"] ==
             "declared_subscription_marginal_and_opportunity_cost"

    # Reset forecasts are not permission to consume a stale allowance.
    Accounts.transition(account.id, "pause")
    PlanCache.reset()
    :ok = Planner.refresh()
    assert :error = PlanCache.get("ixway/codex-batch")
  end

  test "keyed subscription placement uses declared costs, published refills and the batch reserve" do
    alias Ixway.Batches.Scheduler
    alias Ixway.Gateway.Subscription
    alias Ixway.Subscriptions

    now = DateTime.utc_now(:second)
    unix = DateTime.to_unix(now)
    reset = unix + 90
    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)

    [backend] = gateway[:backends]

    config = %{"marginal_usd_per_request" => 0.25, "scarcity_usd_per_request" => 2}

    updated =
      Map.merge(backend, %{auth: {:bearer, "synthetic-planning-key"}, subscription: config})

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :backends, [updated]))
    Registry.reload()
    {:ok, current} = Registry.backend(backend.id)
    {:ok, intent} = Registry.intent("ixway/economy")

    window = %{"name" => "short", "used_percent" => 100, "reset_at" => reset}
    weekly = %{"name" => "weekly", "used_percent" => 50, "reset_at" => unix + 2000}
    feed = %{"observed_at" => unix - 2, "windows" => [window, weekly], "source" => "test"}

    assert {:ok, _} = Subscriptions.observe(backend.id, feed, Subscription.identity(current))
    :sys.get_state(Planner)
    until = DateTime.add(now, 600)
    unconfirmed = Planner.horizon(intent, now, until)

    assert Scheduler.choose(unconfirmed, 100, 100, unix, unix + 600, [], %{})["reason"] ==
             "incomplete_horizon"

    feed = %{
      feed
      | "observed_at" => unix - 1,
        "windows" => [Map.put(window, "refill_on_reset", true), weekly]
    }

    assert {:ok, _} = Subscriptions.observe(backend.id, feed, Subscription.identity(current))
    :sys.get_state(Planner)

    assert [{:ok, row}] = Planner.rebuild(now)
    assert [present, after_refill] = row.document["segments"]
    assert [first] = present["facts"]
    assert first["request_cost_usd"] == 2.25
    refute first["batch_account_available"]
    assert [projected] = after_refill["facts"]
    assert projected["quota_forecast"]
    assert projected["request_cost_usd"] == 1.25
    assert projected["batch_account_available"]
    refute Jason.encode!(row.document) =~ "synthetic-planning-key"

    plans = Enum.map(row.document["segments"], &{:ok, &1})
    chosen = Scheduler.choose(plans, 100, 100, unix, unix + 600, [], %{})
    assert chosen["start"] == reset
    assert [evidence] = chosen["price_rows"]
    assert evidence["subscription_revision"] == projected["subscription_revision"]
    assert evidence["cost_basis"] == "declared_subscription_marginal_and_opportunity_cost"
    assert {:error, :subscription_unavailable} = Subscription.authorize(current, :batch)

    # Price changes invalidate the plan without requiring a new quota observation.
    priced = put_in(updated, [:subscription, "marginal_usd_per_request"], 1.25)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :backends, [priced]))
    Registry.reload()
    Planner.refresh()
    assert :error = PlanCache.get(intent.name)
    assert [_, {:ok, repriced}] = Planner.horizon(intent, now, until)
    assert hd(repriced["facts"])["request_cost_usd"] == 2.25
    refute hd(repriced["facts"])["subscription_revision"] == projected["subscription_revision"]

    # The shared plan represents work with no personal claim on an owner's reserve.
    owner = %{"user_id" => Ecto.UUID.generate(), "reserve_percent" => 50, "window" => "weekly"}
    gated = Application.fetch_env!(:ixway, Ixway.Gateway)

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(gated, :subscription_owners, %{backend.id => owner})
    )

    Registry.reload()
    assert [_, {:ok, protected}] = Planner.horizon(intent, now, until)
    refute hd(protected["facts"])["batch_account_available"]

    Application.put_env(:ixway, Ixway.Gateway, gated)
    Registry.reload()

    # Provider-wide denial is independent of a window's declared refill.
    assert {:ok, _} =
             Subscriptions.observe(
               backend.id,
               Map.merge(feed, %{"observed_at" => unix, "allowed" => false}),
               Subscription.identity(current)
             )

    :sys.get_state(Planner)
    Planner.refresh()
    assert :error = PlanCache.get(intent.name)
    assert [_, {:ok, future}] = Planner.horizon(intent, now, until)
    refute hd(future["facts"])["batch_account_available"]
  end

  test "quota publication and cooldown evict only economic profiles using that connection" do
    alias Ixway.Gateway.{Subscription, SubscriptionQuota}

    gateway = Application.fetch_env!(:ixway, Ixway.Gateway)
    [source] = gateway[:backends]
    [template] = gateway[:intents]
    cost = %{"marginal_usd_per_request" => 0, "quota" => "optional"}

    backends =
      for id <- ["priced-a", "priced-b"],
          do: Map.merge(source, %{id: id, subscription: cost, auth: {:bearer, "synthetic-#{id}"}})

    a = %{backend: "priced-a", model: "plan-model"}
    b = %{backend: "priced-b", model: "plan-model"}

    profiles = [
      %{template | name: "ixway/priced-a", targets: [a]},
      %{template | name: "ixway/priced-b", targets: [b]},
      Map.merge(template, %{name: "ixway/reserve-a", targets: [b, a], fallbacks: %{capacity: a}})
    ]

    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.merge(gateway, backends: backends, intents: profiles)
    )

    Registry.reload()

    {:ok, backend} = Registry.backend(a.backend)
    identity = Subscription.identity(backend)
    now = System.system_time(:second)
    plan = %{"valid_from" => now - 1, "valid_until" => now + 60, "generation" => "fixture"}

    observation = %{
      "source" => "test",
      "observed_at" => now,
      "windows" => [%{"name" => "weekly", "reset_at" => now + 45, "used_percent" => 40}]
    }

    # Both events use the same public notifications as production.
    for publish <- [
          fn ->
            assert {:ok, _} = Ixway.Subscriptions.observe(backend.id, observation, identity)
          end,
          fn -> SubscriptionQuota.block(backend.id, identity, 429) end
        ] do
      Enum.each(profiles, &PlanCache.put(&1.name, plan))
      publish.()
      :sys.get_state(Planner)
      assert :error = PlanCache.get("ixway/priced-a")
      assert :error = PlanCache.get("ixway/reserve-a")
      assert {:ok, ^plan} = PlanCache.get("ixway/priced-b")
    end

    # Only a profile's primary candidates add allowance boundaries to its pricing horizon.
    {:ok, other} = Registry.intent("ixway/priced-b")

    Settings.put("routing.profiles", %{
      "priced-b/plan-model" => %{
        "ttft_ms" => 100,
        "output_tps" => 100,
        "source_ref" => "declared/test"
      }
    })

    assert [{:ok, single}] =
             Planner.horizon(other, DateTime.from_unix!(now), DateTime.from_unix!(now + 60))

    assert single["valid_until"] == now + 60
  end

  test "joint placement persists sibling reservations while leaving running work fixed" do
    alias Ixway.Batches
    alias Ixway.Batches.{Cipher, Scheduler}
    Settings.put("routing.batches_enabled", true)
    now = DateTime.utc_now(:second)

    for usage <- ~w(input output) do
      Repo.insert!(%PriceRow{
        pattern: "plan-model",
        usage_type: usage,
        backend_id: "plan-cloud",
        effective_from: now,
        usd_per_million: Decimal.new("2"),
        provenance: "catalog"
      })
    end

    Table.refresh()
    {:ok, key, token} = Keys.create_key(%{name: "joint-work"})

    params = %{
      "idempotency_key" => "joint",
      "expires_in_seconds" => 600,
      "requests" =>
        for(
          id <- ~w(one two),
          do: %{
            "custom_id" => id,
            "path" => "/v1/messages",
            "body" => %{"model" => "ixway/economy", "max_tokens" => 100}
          }
        )
    }

    {:ok, batch_json} = Batches.submit(key, token, params)
    batch = Repo.get!(Batch, batch_json.id)
    [one, two] = Repo.all(from i in Item, order_by: i.position)
    {:ok, request} = Cipher.open(one.payload, one.id <> ":payload")
    assert :ready = Scheduler.prepare(one, batch, request, now)
    first = Repo.get!(Item, one.id)
    second = Repo.get!(Item, two.id)
    assert first.schedule["joint_size"] == 2
    assert first.schedule["finish"] <= second.schedule["start"]
    Repo.update!(change(first, state: "running"))
    {:ok, request} = Cipher.open(two.payload, two.id <> ":payload")
    assert {:snooze, _} = Scheduler.prepare(two, batch, request, now)
    assert Repo.get!(Item, one.id).schedule == first.schedule
    assert Repo.get!(Item, two.id).schedule["start"] >= first.schedule["finish"]
  end

  test "a legacy reservation on another intent's endpoint still occupies shared hardware" do
    alias Ixway.Batches
    alias Ixway.Batches.{Cipher, Scheduler}

    Settings.put("routing.batches_enabled", true)
    now = DateTime.utc_now(:second)
    unix = DateTime.to_unix(now)
    {:ok, primary} = Registry.backend("plan-cloud")
    primary = %{primary | resource_group: "batch-shared-gpu"}
    Registry.put_backend(primary)
    Registry.put_backend(%{primary | id: "plan-other-endpoint"})

    for usage <- ~w(input output) do
      Repo.insert!(%PriceRow{
        pattern: "plan-model",
        usage_type: usage,
        backend_id: "plan-cloud",
        effective_from: now,
        usd_per_million: Decimal.new("2"),
        provenance: "catalog"
      })
    end

    Table.refresh()
    {:ok, key, token} = Keys.create_key(%{name: "legacy-shared-work"})

    params = %{
      "expires_in_seconds" => 600,
      "requests" => [
        %{
          "custom_id" => "one",
          "path" => "/v1/messages",
          "body" => %{"model" => "ixway/economy", "max_tokens" => 100}
        }
      ]
    }

    {:ok, reserved} = Batches.submit(key, token, Map.put(params, "idempotency_key", "reserved"))
    reserved_item = Repo.one!(from i in Item, where: i.batch_id == ^reserved.id)

    Repo.update!(
      change(reserved_item,
        scheduled_at: now,
        schedule: %{
          "start" => unix,
          "finish" => unix + 90,
          "backends" => ["plan-other-endpoint"]
        }
      )
    )

    {:ok, fresh} = Batches.submit(key, token, Map.put(params, "idempotency_key", "fresh"))
    batch = Repo.get!(Batch, fresh.id)
    item = Repo.one!(from i in Item, where: i.batch_id == ^fresh.id)
    {:ok, request} = Cipher.open(item.payload, item.id <> ":payload")
    assert {:snooze, _} = Scheduler.prepare(item, batch, request, now)
    scheduled = Repo.get!(Item, item.id).schedule
    assert scheduled["start"] >= unix + 90
    assert scheduled["capacity_keys"] == ["resource:batch-shared-gpu"]
  end

  test "worker persists future placement, releases its Oban slot, and rechecks before claiming" do
    alias Ixway.Batches
    alias Ixway.Batches.{Client, Worker}
    Settings.put("routing.batches_enabled", true)
    # Scheduling is automatic within the explicitly enabled batch lane, without
    # a second opt-in. The end of this test proves a stored false releases it.
    assert {:ok, %{value: true, source: :default}} = Settings.resolve("routing.batch_scheduling")
    now = DateTime.utc_now(:second)

    for type <- ["input", "output"],
        {left, right, rate} <- [
          {now, DateTime.add(now, 120), "10"},
          {DateTime.add(now, 120), nil, "1"}
        ] do
      Repo.insert!(%PriceRow{
        pattern: "plan-model",
        usage_type: type,
        backend_id: "plan-cloud",
        effective_from: left,
        effective_to: right,
        usd_per_million: Decimal.new(rate),
        provenance: "catalog"
      })
    end

    Table.refresh()
    {:ok, key, token} = Keys.create_key(%{name: "scheduled-work"})

    params = %{
      "idempotency_key" => "future",
      "expires_in_seconds" => 600,
      "requests" => [
        %{
          "custom_id" => "one",
          "path" => "/v1/chat/completions",
          "body" => %{
            "model" => "ixway/economy",
            "max_tokens" => 100,
            "messages" => [%{"role" => "user", "content" => "hello"}]
          }
        }
      ]
    }

    {:ok, batch} = Batches.submit(key, token, params)
    item = Repo.one!(Item)

    assert {:snooze, seconds} =
             Worker.perform(%Oban.Job{args: %{"item_id" => item.id}, attempt: 1})

    assert seconds in 1..60
    deferred = Repo.get!(Item, item.id)
    assert deferred.state == "pending"
    assert deferred.payload != nil
    assert deferred.schedule["reason"] == "future_window"
    assert deferred.scheduled_at == DateTime.add(now, 120)
    assert {:ok, %{requests: [%{scheduled_at: scheduled}]}} = Batches.fetch(key.id, batch.id)
    assert scheduled == deferred.scheduled_at

    config = Application.get_env(:ixway, Client)
    Application.put_env(:ixway, Client, req_options: [plug: {Req.Test, ScheduledBatch}])

    on_exit(fn ->
      if config,
        do: Application.put_env(:ixway, Client, config),
        else: Application.delete_env(:ixway, Client)
    end)

    Req.Test.stub(ScheduledBatch, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-key") == [token]
      Req.Test.json(conn, %{answer: "done"})
    end)

    # Withdrawing scheduling doesn't leave a stale scheduled_at as a barrier.
    Settings.put("routing.batch_scheduling", false)
    assert :ok = Worker.perform(%Oban.Job{args: %{"item_id" => item.id}, attempt: 1})
    assert Repo.get!(Item, item.id).state == "completed"
  end
end
