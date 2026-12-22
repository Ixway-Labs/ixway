defmodule Ixway.Gateway.RefusalTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Key, Refusal}

  doctest Refusal

  defp refusal(cause, spent, estimate) do
    %{
      key: %Key{name: "laptop"},
      cause: cause,
      window: "daily",
      limit_micro: 1_000_000,
      spent_micro: spent,
      estimate_micro: estimate,
      resets_at: ~U[2026-09-26 00:00:00Z]
    }
  end

  describe "budget_message/1" do
    test "a key at its limit has reached its budget, and says when it resets" do
      message = Refusal.budget_message(refusal(:reached, 1_000_000, 0))

      assert message ==
               ~s(Key "laptop" has reached its $1.00 daily budget ) <>
                 "(resets 2026-09-26 00:00 UTC). Ask your ixway operator to raise the budget."
    end

    test "a request whose worst case would pass the limit says so, not that the key is exhausted" do
      message = Refusal.budget_message(refusal(:would_exceed, 500_000, 600_000))

      assert message =~ ~s(Key "laptop" is at $0.50 of its $1.00 daily budget)
      assert message =~ "this request's worst case ($0.60, priced at its full output-token cap)"
      assert message =~ "would exceed it"
      assert message =~ "2026-09-26 00:00 UTC"
      refute message =~ "has reached"
    end
  end

  test "the reset header is ISO 8601 in UTC" do
    assert Refusal.reset_header(refusal(:reached, 1_000_000, 0)) == "2026-09-26T00:00:00Z"
  end

  test "a budget's retry-after is the whole seconds to its reset, never below one" do
    resets_at = ~U[2026-09-26 00:00:00Z]
    assert Refusal.budget_retry_after(resets_at, ~U[2026-09-25 23:00:00Z]) == 3600
    assert Refusal.budget_retry_after(resets_at, ~U[2026-09-25 23:59:59.900Z]) == 1
    assert Refusal.budget_retry_after(resets_at, ~U[2026-09-26 00:00:05Z]) == 1
  end

  test "the recorded error carries the facts as fields, and the refusal's dimension" do
    error = Refusal.budget_error(refusal(:would_exceed, 500_000, 600_000), "the message")

    assert error == %{
             "type" => "rate_limit_error",
             "dimension" => "budget",
             "cause" => "would_exceed",
             "key" => "laptop",
             "window" => "daily",
             "budget_usd" => "1.000000",
             "spent_usd" => "0.500000",
             "estimate_usd" => "0.600000",
             "resets_at" => "2026-09-26T00:00:00Z",
             "message" => "the message"
           }
  end

  describe "refused?/2" do
    test "every error a refusal is recorded with reads back as a refusal" do
      key = %Key{name: "laptop", rpm_limit: 60, tpm_limit: 100_000}

      errors = [
        Refusal.budget_error(refusal(:reached, 1_000_000, 0), "m"),
        Refusal.budget_error(refusal(:would_exceed, 500_000, 600_000), "m"),
        Refusal.rate_error(key, :rpm, "m"),
        Refusal.rate_error(key, :tpm, "m")
      ]

      for error <- errors do
        assert error["dimension"] in Refusal.dimensions()
        assert Refusal.refused?("gateway_error", error), "not a refusal: #{inspect(error)}"
      end

      # And every declared dimension is one the writers above produce, so the
      # list cannot carry a value nothing records.
      assert errors |> Enum.map(& &1["dimension"]) |> Enum.uniq() |> Enum.sort() ==
               Enum.sort(Refusal.dimensions())
    end

    test "a refusal needs both the status and a known dimension" do
      refute Refusal.refused?("gateway_error", nil)
      refute Refusal.refused?("gateway_error", %{"dimension" => "other"})
      refute Refusal.refused?("gateway_error", %{dimension: "rpm"})
      refute Refusal.refused?("ok", %{"dimension" => "rpm"})
      refute Refusal.refused?("client_cancelled", %{"dimension" => "budget"})
      refute Refusal.refused?(nil, nil)
    end
  end

  describe "rate_message/3" do
    test "an RPM refusal names the limit and when to retry" do
      key = %Key{name: "laptop", rpm_limit: 60}

      assert Refusal.rate_message(key, :rpm, 17) ==
               ~s(Key "laptop" has used its limit of 60 requests per minute for this UTC minute. ) <>
                 "Retry in 17s, when the next minute starts."
    end

    test "a TPM refusal explains which settled tokens count and when to retry" do
      message = Refusal.rate_message(%Key{name: "laptop", tpm_limit: 100_000}, :tpm, 5)
      assert message =~ "has used its limit of 100,000 tokens per minute"
      assert message =~ "uncached input, cache writes and output; cache reads excluded"
      assert message =~ "Retry in 5s, when the next minute starts."
    end
  end

  test "every Codex cause reads as a sentence, never as a token" do
    for cause <- [
          :status_unknown,
          {:state, "paused"},
          {:state, "reauth_required"},
          {:state, "something_new"},
          :token_expiring,
          :key_not_allowed,
          :model_not_allowed,
          :quota_stale,
          {:blocked, 429},
          {:blocked, nil},
          :quota_denied,
          :quota_unreported,
          {:window_reset, 1},
          {:quota_exhausted, 100, 1_790_000_000, "unknown"},
          {:reserved, 85, nil}
        ] do
      text = Refusal.codex_cause(cause)
      refute text =~ "_", "#{inspect(cause)} leaked a token: #{text}"
    end

    assert Refusal.codex_cause({:quota_exhausted, 100, 1_790_000_000, "unknown"}) =~
             "used 100% of a quota window (resets 2026-09-21 "
  end

  test "money keeps two decimals, and more only where two would read as zero" do
    assert Refusal.money(0) == "$0.00"
    assert Refusal.money(1_005_000) == "$1.01"
    assert Refusal.money(999_999) == "$1.00"
    assert Refusal.money(25_000_000) == "$25.00"
    assert Refusal.money(123) == "$0.000123"
  end
end
