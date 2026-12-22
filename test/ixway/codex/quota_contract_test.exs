defmodule Ixway.Codex.QuotaContractTest do
  use ExUnit.Case, async: true

  alias Ixway.Codex.Contract

  test "account policy retains independent pool identity and refuses control characters" do
    policy = %{
      "models" => ["gpt-test"],
      "key_ids" => [Ecto.UUID.generate()],
      "pool_id" => "independent"
    }

    assert {:ok, normalized} = Contract.policy(policy)
    assert normalized["pool_id"] == "independent"

    assert {:error, :invalid_account_policy} =
             Contract.policy(%{policy | "pool_id" => "invalid\nidentity"})
  end

  test "account policy may allow no keys yet, but must name a model" do
    policy = %{"models" => ["gpt-test"], "key_ids" => []}

    assert {:ok, %{"key_ids" => []}} = Contract.policy(policy)
    assert {:error, :invalid_account_policy} = Contract.policy(%{policy | "models" => []})
  end

  test "authenticated usage preserves purchased credits with or without an echoed account ID" do
    now = System.system_time(:second)
    account_id = "provider-account"

    body = %{
      "account_id" => account_id,
      "credits" => %{"has_credits" => true, "unlimited" => false, "balance" => "5.25"},
      "rate_limit" => %{
        "allowed" => false,
        "limit_reached" => true,
        "primary_window" => %{"used_percent" => 100, "reset_at" => now + 300}
      }
    }

    assert {:ok, %{"allowed" => false, "purchased_credit_state" => "available"}} =
             Contract.account_quota(body, now, account_id)

    assert {:ok, %{"purchased_credit_state" => "depleted"}} =
             Contract.account_quota(put_in(body, ["credits", "balance"], "0"), now, account_id)

    assert {:ok, %{"purchased_credit_state" => "unknown"}} =
             Contract.account_quota(put_in(body, ["credits", "balance"], nil), now, account_id)

    assert {:ok, %{"purchased_credit_state" => "available"}} =
             Contract.account_quota(Map.delete(body, "account_id"), now, account_id)

    assert {:error, :invalid_quota} = Contract.account_quota(body, now, "different")

    for {control, allowed?} <- [
          {nil, true},
          {%{"reached" => false}, true},
          {%{"reached" => true}, false},
          {%{"reached" => "false"}, false}
        ] do
      assert {:ok,
              %{
                "purchased_credit_state" => "available",
                "purchased_credit_spend_allowed" => ^allowed?
              }} =
               Contract.account_quota(Map.put(body, "spend_control", control), now, account_id)
    end
  end

  test "quota normalization retains model buckets and stable duration independent of slot order" do
    now = System.system_time(:second)
    short = %{"used_percent" => 20, "reset_at" => now + 3600, "limit_window_seconds" => 18_000}
    weekly = %{short | "limit_window_seconds" => 604_800}

    rate = %{
      "allowed" => true,
      "limit_reached" => false,
      "primary_window" => short,
      "secondary_window" => weekly
    }

    extra = %{
      "metered_feature" => "codex_spark",
      "limit_name" => "GPT-TEST",
      "rate_limit" => %{rate | "secondary_window" => nil}
    }

    body = %{"rate_limit" => rate, "additional_rate_limits" => [extra], "plan_type" => "plus"}

    assert {:ok, quota} = Contract.quota(body, now)

    assert Enum.map(quota["windows"], & &1["bucket"]) == [
             "all-models",
             "all-models",
             "codex_spark"
           ]

    assert List.last(quota["windows"])["models"] == ["gpt-test"]

    swapped =
      put_in(body, ["rate_limit"], %{
        rate
        | "primary_window" => weekly,
          "secondary_window" => short
      })

    assert {:ok, reordered} = Contract.quota(swapped, now)
    assert Enum.sort(reordered["windows"]) == Enum.sort(quota["windows"])

    assert {:error, :invalid_quota} =
             Contract.quota(
               put_in(
                 body,
                 ["additional_rate_limits", Access.at(0), "metered_feature"],
                 "bad\nfeature"
               ),
               now
             )
  end
end
