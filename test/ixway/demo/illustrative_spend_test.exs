defmodule Ixway.Demo.IllustrativeSpendTest do
  use ExUnit.Case, async: true
  alias Ixway.Demo.IllustrativeSpend

  test "fictional rates reconcile stored scripted usage without pricing the ledger" do
    rows = [row("ixway-demo/efficient-v2"), row("ixway-demo/capable-v2")]
    report = IllustrativeSpend.compute(rows)
    assert report.requests == 2
    assert report.covered_requests == 2
    assert report.uncovered_requests == 0
    assert report.ledger_pricing == %{unpriced: 2}
    # Per efficient request: 1 + 4 + 0.1 + 1.25; capable costs three times that.
    assert Decimal.equal?(report.illustrative_usd, Decimal.new("25.4"))
    assert report.rate_card.version == "larkspur-fictional-usd-v2"
    assert report.rate_card.currency == "USD"
    assert report.label =~ "Illustrative"
    assert Enum.all?(rows, & &1.unpriced)
  end

  test "unknown models and missing counts disclose uncovered amounts rather than zero" do
    unknown = row("unknown")
    missing = put_in(row("ixway-demo/efficient-v2"), [:usage, "input_tokens"], nil)
    report = IllustrativeSpend.compute([unknown, missing])
    assert report.covered_requests == 0
    assert report.uncovered_requests == 2
    assert report.illustrative_usd == nil
    assert Enum.all?(report.entries, &is_nil(&1.illustrative_usd))
    assert IllustrativeSpend.compute([]).illustrative_usd == nil
    partial = IllustrativeSpend.compute([row("ixway-demo/efficient-v2"), unknown])
    assert partial.covered_requests + partial.uncovered_requests == partial.requests
    assert Decimal.equal?(partial.illustrative_usd, Decimal.new("6.35"))
  end

  test "incomplete usage and incompatible cache semantics remain uncovered" do
    for {key, value} <- [
          {"usage_complete", false},
          {"input_includes_cached", true},
          {"cache_write_1h_tokens", 10},
          {"input_tokens", -1}
        ] do
      report =
        IllustrativeSpend.compute([put_in(row("ixway-demo/efficient-v2"), [:usage, key], value)])

      assert report.covered_requests == 0
      assert report.illustrative_usd == nil
    end
  end

  defp row(model) do
    %{
      id: model,
      resolved_model: model,
      unpriced: true,
      usage:
        Map.new(
          ~w(input_tokens output_tokens cache_read_tokens cache_write_5m_tokens),
          &{&1, 1_000_000}
        )
        |> Map.put("input_includes_cached", false)
    }
  end
end
