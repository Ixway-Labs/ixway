defmodule Ixway.Gateway.BudgetAdmissionTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Budget, Key}

  @moduletag obligation: "budget.admission"

  describe "enforce/2" do
    setup do
      key = %Key{
        id: Ecto.UUID.generate(),
        name: "laptop",
        budget_usd: Decimal.new("1.00"),
        budget_window: "daily"
      }

      now = DateTime.utc_now()
      window = Budget.window_key("daily", now)
      %{key: key, window: window, tomorrow: Budget.window_end("daily", now)}
    end

    @tag scenario: "under"
    test "a key with room for this request's worst case passes", %{key: key, window: window} do
      Budget.record_spend(key.id, window, 500_000)
      assert Budget.enforce(key, 400_000) == :ok
    end

    @tag scenario: "over"
    test "room left, but this request's worst case would pass the limit", %{
      key: key,
      window: window,
      tomorrow: tomorrow
    } do
      Budget.record_spend(key.id, window, 500_000)

      assert {:error, {:budget_exhausted, refusal}} = Budget.enforce(key, 600_000)
      assert refusal.cause == :would_exceed
      assert refusal.key == key
      assert refusal.window == "daily"
      assert refusal.spent_micro == 500_000
      assert refusal.estimate_micro == 600_000
      assert refusal.limit_micro == 1_000_000
      assert refusal.resets_at == tomorrow

      # check/2 is the same decision with the detail dropped.
      assert Budget.check(key, 600_000) == {:error, :budget_exhausted}
    end

    @tag scenario: "reached"
    test "a key at its limit has reached it, whatever the estimate", %{key: key, window: window} do
      Budget.record_spend(key.id, window, 1_000_000)

      assert {:error, {:budget_exhausted, %{cause: :reached, spent_micro: 1_000_000}}} =
               Budget.enforce(key, 0)
    end

    @tag scenario: "exact"
    test "accepts an exact fit and refuses one micro-USD over", %{key: key, window: window} do
      assert :ok = Budget.record_spend(key.id, window, 999_999)
      assert :ok = Budget.enforce(key, 1)

      assert {:error, {:budget_exhausted, %{cause: :would_exceed, estimate_micro: 2}}} =
               Budget.enforce(key, 2)
    end

    @tag scenario: "unlimited"
    test "an unlimited key has no admission ceiling", %{key: key} do
      assert :ok = Budget.enforce(%{key | budget_usd: nil}, 1_000_001)
    end
  end
end
