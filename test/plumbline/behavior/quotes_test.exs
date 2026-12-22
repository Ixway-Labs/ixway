defmodule Ixway.Economics.QuoteLimitsTest do
  use ExUnit.Case, async: true
  alias Ixway.Economics.Quotes

  @moduletag obligation: "quotes.limits"
  @claims %{"cost" => %{"kind" => "upper_bound", "amount" => "1.000001"}}

  @tag scenario: "ceiling"
  test "a cost ceiling requires a real upper bound and accepts exact equality" do
    assert :ok = Quotes.cap(@claims, "1.000001")
    assert :ok = Quotes.cap(@claims, "2")
    assert :ok = Quotes.cap(nil, nil)
    assert {:error, :cost_cap_exceeded} = Quotes.cap(@claims, "1.000000")
    assert {:error, :bound_unavailable} = Quotes.cap(nil, "2")
    assert {:error, :bound_unavailable} = Quotes.cap(%{"cost" => %{"kind" => "estimate"}}, "2")
  end

  @tag scenario: "decimal"
  test "bounds the length and exponent of a decimal cap and rejects partial parses" do
    full = String.duplicate("0", 31) <> "2"
    assert :ok = Quotes.cap(@claims, full)
    assert {:error, :bound_unavailable} = Quotes.cap(@claims, "0" <> full)
    assert {:error, :bound_unavailable} = Quotes.cap(@claims, 2)

    for invalid <- ["-1", "2usd", "", "1e19", "NaN"] do
      assert {:error, :cost_cap_exceeded} = Quotes.cap(@claims, invalid)
    end
  end

  @tag scenario: "tokens"
  test "keeps the largest output limit only if all supplied limits are valid" do
    assert Quotes.output_cap(%{
             "max_tokens" => 1,
             "max_output_tokens" => 9,
             "max_completion_tokens" => 4
           }) == 9

    assert Quotes.output_cap(%{}) == nil

    for invalid <- [0, -1, "1", 1.5] do
      assert Quotes.output_cap(%{"max_tokens" => 1, "max_output_tokens" => invalid}) == nil
    end
  end

  @tag scenario: "scope"
  test "binds routing and session headers independently of credentials and receipt data" do
    scoped = [{"x-ixway-residency", "local_only"}, {"x-session-id", "session"}]

    other =
      for header <-
            ~w(x-ixway-key x-ixway-quote x-ixway-receipt-token x-ixway-max-cost-usd accept),
          do: {header, "unused"}

    assert Quotes.scope_headers(other ++ Enum.reverse(scoped)) == scoped
    assert Quotes.request_hash(%{}, scoped ++ other) == Quotes.request_hash(%{}, scoped)
    refute Quotes.request_hash(%{}, scoped) == Quotes.request_hash(%{}, [])
  end
end
