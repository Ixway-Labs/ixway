defmodule Ixway.Subscriptions.QuotaTest do
  use ExUnit.Case, async: true
  alias Ixway.Subscriptions.Quota

  test "normalized observations retain explicit duration and model scope while stripping extra data" do
    now = System.system_time(:second)

    window = %{
      "name" => "short",
      "duration_seconds" => 18_000,
      "bucket" => "coding",
      "models" => ["glm-test"],
      "used_percent" => 100,
      "reset_at" => now + 10,
      "access_token" => "secret"
    }

    body = %{"observed_at" => now, "source" => "fixture", "windows" => [window]}
    assert {:ok, quota} = Quota.normalize(body, now)
    assert hd(quota["windows"]) == Map.delete(window, "access_token")

    for {field, value} <- [
          {"duration_seconds", 0},
          {"duration_seconds", 31_622_401},
          {"models", []},
          {"bucket", "bad\nname"}
        ] do
      assert {:error, :invalid_quota_observation} =
               Quota.normalize(put_in(body, ["windows", Access.at(0), field], value), now)
    end
  end

  test "explicit refills require a reported reset and a boolean declaration" do
    now = System.system_time(:second)
    window = %{"name" => "short", "used_percent" => 80, "reset_at" => now + 30}
    body = %{"observed_at" => now, "source" => "test", "windows" => [window]}

    for value <- [true, false] do
      assert {:ok, quota} =
               Quota.normalize(
                 put_in(body, ["windows", Access.at(0), "refill_on_reset"], value),
                 now
               )

      assert hd(quota["windows"])["refill_on_reset"] == value
    end

    for changes <- [
          %{"refill_on_reset" => "true"},
          %{"refill_on_reset" => true, "reset_at" => nil}
        ] do
      assert {:error, _} =
               Quota.normalize(%{body | "windows" => [Map.merge(window, changes)]}, now)
    end
  end

  test "normalizes independent windows without inventing balances or resets" do
    now = System.system_time(:second)

    body = %{
      "observed_at" => now,
      "source" => "provider_api",
      "windows" => [
        %{"name" => "five_hour", "used_percent" => 80, "reset_at" => now + 300},
        %{"name" => "weekly", "used_percent" => 95, "reset_at" => now + 86_400}
      ]
    }

    assert {:ok, quota} = Quota.normalize(body, now)
    assert length(quota["windows"]) == 2

    assert {:error, _} =
             Quota.normalize(put_in(body, ["windows", Access.at(0), "used_percent"], -1), now)

    assert {:error, _} = Quota.normalize(%{body | "observed_at" => now + 1}, now)
    assert {:error, _} = Quota.normalize(%{body | "windows" => []}, now)

    assert {:ok, unknown_reset} =
             Quota.normalize(put_in(body, ["windows", Access.at(0), "reset_at"], nil), now)

    assert hd(unknown_reset["windows"])["reset_at"] == nil
  end

  test "ZAI keeps every token window and leaves unreported reset unknown" do
    now = System.system_time(:second)

    body = %{
      "success" => true,
      "data" => %{
        "limits" => [
          %{"type" => "TOKENS_LIMIT", "percentage" => 37, "unit" => 3, "number" => 5},
          %{"type" => "TOKENS_LIMIT", "percentage" => 92, "unit" => 6, "number" => 1},
          %{"type" => "TIME_LIMIT", "percentage" => 100}
        ]
      }
    }

    assert {:ok, quota} = Quota.zai(body, now)
    assert Enum.map(quota["windows"], & &1["used_percent"]) == [37, 92]
    assert Enum.all?(quota["windows"], &is_nil(&1["reset_at"]))
    assert hd(quota["windows"])["duration_seconds"] == 18_000
    assert hd(quota["windows"])["bucket"] == "tokens"
    refute Map.has_key?(List.last(quota["windows"]), "duration_seconds")
    assert {:error, _} = Quota.zai(%{"data" => %{"limits" => []}}, now)
  end
end
