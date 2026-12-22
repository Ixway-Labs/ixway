defmodule Ixway.Gateway.BudgetTest do
  # The budget ETS table is a single named table owned by KeyCache, so these
  # tests share global state and cannot run async.
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Budget
  alias Ixway.Gateway.Key
  alias Ixway.Gateway.Keys

  describe "window_key/2" do
    test "daily windows split on UTC midnight" do
      assert Budget.window_key("daily", ~U[2026-03-15 23:59:59Z]) == {:daily, "2026-03-15"}
      assert Budget.window_key("daily", ~U[2026-03-16 00:00:00Z]) == {:daily, "2026-03-16"}
    end

    test "weekly windows follow ISO weeks across the Sunday/Monday edge" do
      # ISO week 1 of 2026 runs Mon 2025-12-29 through Sun 2026-01-04.
      assert Budget.window_key("weekly", ~U[2025-12-29 00:00:00Z]) == {:weekly, 2026, 1}
      assert Budget.window_key("weekly", ~U[2026-01-04 23:59:59Z]) == {:weekly, 2026, 1}
      assert Budget.window_key("weekly", ~U[2026-01-05 00:00:00Z]) == {:weekly, 2026, 2}
    end

    test "monthly windows split on the calendar month" do
      assert Budget.window_key("monthly", ~U[2026-01-31 23:59:59Z]) == {:monthly, 2026, 1}
      assert Budget.window_key("monthly", ~U[2026-02-01 00:00:00Z]) == {:monthly, 2026, 2}
    end
  end

  describe "window_start/2" do
    test "returns the UTC start of the containing window" do
      assert Budget.window_start("daily", ~U[2026-03-15 17:30:00Z]) == ~U[2026-03-15 00:00:00Z]

      # Sunday 2026-01-04 belongs to the ISO week starting Monday 2025-12-29.
      assert Budget.window_start("weekly", ~U[2026-01-04 12:00:00Z]) == ~U[2025-12-29 00:00:00Z]

      assert Budget.window_start("monthly", ~U[2026-02-15 08:00:00Z]) ==
               ~U[2026-02-01 00:00:00Z]
    end
  end

  describe "record_spend/3 and spent_micro/2" do
    test "spend accumulates per {key, window} counter" do
      key_id = Ecto.UUID.generate()
      window = {:daily, "2026-08-02"}

      assert Budget.spent_micro(key_id, window) == 0

      assert :ok = Budget.record_spend(key_id, window, 100)
      assert :ok = Budget.record_spend(key_id, window, 250)
      assert Budget.spent_micro(key_id, window) == 350

      # Zero-cost requests are a no-op, not a counter write.
      assert :ok = Budget.record_spend(key_id, window, 0)
      assert Budget.spent_micro(key_id, window) == 350

      # A different window is a separate counter.
      assert Budget.spent_micro(key_id, {:daily, "2026-08-03"}) == 0
    end
  end

  describe "check/1" do
    test "a key without a budget always passes" do
      assert Budget.check(%Key{id: Ecto.UUID.generate(), budget_usd: nil}) == :ok
    end

    test "passes under budget, fails at and over the limit" do
      key = %Key{
        id: Ecto.UUID.generate(),
        budget_usd: Decimal.new("1.00"),
        budget_window: "daily"
      }

      window = Budget.window_key("daily", DateTime.utc_now())

      # Nothing recorded yet.
      assert Budget.check(key) == :ok

      # One micro-USD under the $1.00 limit.
      assert :ok = Budget.record_spend(key.id, window, 999_999)
      assert Budget.check(key) == :ok

      # Exactly at the limit — soft limits exhaust at >=, not only >.
      assert :ok = Budget.record_spend(key.id, window, 1)
      assert Budget.check(key) == {:error, :budget_exhausted}

      # And stays exhausted over the limit.
      assert :ok = Budget.record_spend(key.id, window, 500_000)
      assert Budget.check(key) == {:error, :budget_exhausted}
    end
  end

  describe "window_end/2" do
    test "is the start of the next window: midnight, ISO Monday, first of the month" do
      assert Budget.window_end("daily", ~U[2026-03-15 17:30:00Z]) == ~U[2026-03-16 00:00:00Z]
      assert Budget.window_end("daily", ~U[2026-12-31 23:59:59Z]) == ~U[2027-01-01 00:00:00Z]

      # Sunday 2026-01-04 closes the ISO week that began Monday 2025-12-29.
      assert Budget.window_end("weekly", ~U[2026-01-04 12:00:00Z]) == ~U[2026-01-05 00:00:00Z]

      assert Budget.window_end("monthly", ~U[2026-02-15 08:00:00Z]) == ~U[2026-03-01 00:00:00Z]
      assert Budget.window_end("monthly", ~U[2026-12-01 00:00:00Z]) == ~U[2027-01-01 00:00:00Z]
    end
  end

  describe "to_micro/1" do
    test "converts Decimal USD to integer micro-USD" do
      assert Budget.to_micro(nil) == 0
      assert Budget.to_micro(Decimal.new("1.5")) == 1_500_000
      assert Budget.to_micro(Decimal.new("12.345678")) == 12_345_678
    end

    test "rounds sub-micro amounts to the nearest micro-USD" do
      assert Budget.to_micro(Decimal.new("0.0000014")) == 1
      assert Budget.to_micro(Decimal.new("0.0000016")) == 2
    end
  end

  describe "warm/0" do
    test "rebuilds a counter from durable gateway_requests rows" do
      name = "budget-warm-#{System.unique_integer([:positive])}"

      {:ok, key, _token} =
        Keys.create_key(%{name: name, budget_usd: "5.00", budget_window: "daily"})

      now = DateTime.utc_now()
      window = Budget.window_key("daily", now)
      assert Budget.spent_micro(key.id, window) == 0

      {:ok, key_id_bin} = Ecto.UUID.dump(key.id)
      chain_id = "test-chain-#{System.unique_integer([:positive])}"

      base = %{
        virtual_key_id: key_id_bin,
        status: "ok",
        requested_at: now,
        chain_id: chain_id,
        inserted_at: now
      }

      rows = [
        Map.merge(base, %{
          id: Ecto.UUID.bingenerate(),
          idempotency_key: :crypto.strong_rand_bytes(32),
          chain_seq: 1,
          row_hash: :crypto.strong_rand_bytes(32),
          cost_usd: Decimal.new("1.25")
        }),
        Map.merge(base, %{
          id: Ecto.UUID.bingenerate(),
          idempotency_key: :crypto.strong_rand_bytes(32),
          chain_seq: 2,
          row_hash: :crypto.strong_rand_bytes(32),
          cost_usd: Decimal.new("0.50")
        })
      ]

      assert {2, _} = Repo.insert_all("gateway_requests", rows)

      # Exercise upward healing of an existing counter, not just first insert.
      Budget.record_spend(key.id, window, 1)

      assert :ok = Budget.warm()

      assert Budget.spent_micro(key.id, window) == 1_750_000
    end
  end
end
