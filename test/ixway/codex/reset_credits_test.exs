defmodule Ixway.Codex.ResetCreditsTest do
  use ExUnit.Case, async: true

  alias Ixway.Codex.ResetCredits

  test "an intervening redemption updates the count from the detailed response" do
    earlier = ResetCredits.summary(%{"available_count" => 1})

    assert %{"available_count" => 0, "details" => []} =
             ResetCredits.with_details(earlier, %{"available_count" => 0, "credits" => []})
  end

  test "an inconsistent detail response leaves the original observation intact" do
    earlier = ResetCredits.summary(%{"available_count" => 2})

    impossible = %{
      "available_count" => 0,
      "credits" => [%{"id" => "a", "status" => "available", "reset_type" => "codex_rate_limits"}]
    }

    assert ResetCredits.with_details(earlier, impossible) == earlier
  end

  test "only the main weekly allowance at zero remaining can become due" do
    now = System.system_time(:second)

    weekly = %{
      "bucket" => "all-models",
      "limit_window_seconds" => 604_800,
      "used_percent" => 100,
      "reset_at" => now + 3_600
    }

    quota = %{
      "windows" => [weekly],
      "main_limit_reached" => true,
      "additional_limits_allowed" => true
    }

    policy = %{"lead_hours" => 2, "reserve" => 1}
    assert ResetCredits.due_at(quota, policy, now) == now + 3_600
    assert ResetCredits.due_at(quota, %{}, now) == nil
    assert ResetCredits.due_at(quota, policy, now + 3_600) == nil
    assert ResetCredits.due_at(quota, policy, now - 7_200) == nil

    assert ResetCredits.due_at(
             %{quota | "windows" => [%{weekly | "used_percent" => 99}]},
             policy,
             now
           ) == nil
  end

  test "redemption leaves the reserve and selects the earliest unexpired full reset" do
    now = System.system_time(:second)
    late = credit("late", "codex_rate_limits", now + 3_600)
    soon = credit("soon", "codex_rate_limits", now + 300)
    unknown = credit("unknown", "unknown", now + 60)
    resets = %{"available_count" => 3, "credits" => [late, soon, unknown]}

    assert ResetCredits.select(resets, 2, now) == "soon"
    assert ResetCredits.select(resets, 3, now) == nil
    assert ResetCredits.select(resets, 0, now + 400) == nil
    assert ResetCredits.select(%{resets | "credits" => [late]}, 0, now) == nil
  end

  defp credit(id, type, expiry) do
    %{
      "id" => id,
      "status" => "available",
      "reset_type" => type,
      "expires_at" => expiry |> DateTime.from_unix!() |> DateTime.to_iso8601()
    }
  end
end
