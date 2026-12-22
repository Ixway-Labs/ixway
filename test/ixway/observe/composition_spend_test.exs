defmodule Ixway.Observe.Composition.SpendTest do
  use ExUnit.Case, async: true

  alias Ixway.Observe.Composition.Spend

  @buckets [{"input", "input"}, {"output", "output"}]

  test "a recorded zero stays priced ahead of unknown amounts, including mixed buckets" do
    rates = %{1 => %{input: Decimal.new(0), output: Decimal.new("0.001")}}

    rows = [
      row(2, "input", 40, "missing"),
      row(1, "output", 2, nil),
      row(1, "input", 3, "free"),
      row(2, "input", 1, "free")
    ]

    for order <- [rows, Enum.reverse(rows)] do
      assert %{
               priced_tokens: 5,
               unpriced_tokens: 41,
               unpriced_requests: 1,
               buckets: [input, output],
               total_usd: total
             } = Spend.summarize(order, rates, @buckets)

      assert Decimal.equal?(total, "0.002")
      assert Decimal.equal?(output.usd, total)
      assert input.key == "input"
      assert input.unpriced_tokens == 41
      assert Decimal.equal?(input.usd, 0)

      assert [%{name: "free", tokens: 4, usd: zero}, %{name: "missing", usd: nil}] =
               input.children

      assert Decimal.equal?(zero, 0)
    end
  end

  test "no priced rows leave both the bucket and total unpriced" do
    assert %{total_usd: nil, unpriced_tokens: 1, buckets: [%{usd: nil}]} =
             Spend.summarize([row(1, "input", 1, nil)], %{}, @buckets)
  end

  defp row(id, side, tokens, child) do
    %{request_id: id, direction: side, bucket: side, tokens: tokens, child: child}
  end
end
