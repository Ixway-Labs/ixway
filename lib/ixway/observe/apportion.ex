defmodule Ixway.Observe.Apportion do
  @moduledoc """
  Splits a token budget across weighted components so the parts sum **exactly**
  to the whole.

  This is the arithmetic the whole attribution layer rests on, and it is
  separated from everything else so it can be property-tested in isolation.

  ## Why exactness matters more than accuracy

  Component-level token counts are estimates — we do not have the provider's
  tokenizer, and the design accepts that. What is not acceptable is for the
  estimates to disagree with the bill in aggregate. Sum-to-truth normalization
  confines all error to *intra-span splits*: a flame graph may be wrong about
  which of two blocks cost more, and can never be wrong about what the request
  cost.

  That is the difference between a dashboard people trust and one they don't,
  and it only holds if the split is exact by construction rather than by
  rounding luck.

  ## Largest remainder

  Proportional shares are floored, which loses up to one token per component.
  The lost tokens are handed back to the components with the largest discarded
  fractions, ties broken by position. Deterministic, non-negative, and it sums
  to the budget for every input — including the degenerate ones that a naive
  `round/1` gets wrong:

    * every weight zero (a span of empty blocks) — the budget is still real and
      still has to land somewhere;
    * a budget smaller than the component count — most components get nothing,
      and which ones is decided by weight rather than by iteration order;
    * a single component — it takes everything.
  """

  @doc """
  Apportions `budget` across `weights`, returning one integer per weight in the
  same order.

  The sum of the result is exactly `budget` whenever `budget >= 0`, for any
  non-empty `weights`.

  Raises when asked to place a positive budget across no components at all.
  There is no return value that both conserves the budget and has one entry per
  weight, so the only choices are to lose the tokens or to say so — and losing
  them silently is precisely the failure this module exists to make
  impossible. Every caller must decide what an empty component list means for
  it before calling; two of them were quietly dropping real billed tokens.
  """
  @spec split(budget :: non_neg_integer(), weights :: [number()]) :: [non_neg_integer()]
  def split(budget, []) when budget > 0 do
    raise ArgumentError,
          "cannot apportion a budget of #{budget} across zero components without losing it — " <>
            "the caller must decide where these tokens belong"
  end

  def split(_budget, []), do: []
  def split(budget, weights) when budget <= 0, do: Enum.map(weights, fn _weight -> 0 end)

  def split(budget, [_weight]), do: [budget]

  def split(budget, weights) do
    total = Enum.reduce(weights, 0, fn weight, acc -> acc + max(weight, 0) end)

    if total <= 0 do
      # No weight anywhere, but the tokens were still spent. Spreading them
      # evenly is the only unbiased choice; dropping them would break the sum
      # invariant, and giving them all to the first component would invent a
      # ranking the data does not support.
      even(budget, length(weights))
    else
      proportional(budget, weights, total)
    end
  end

  defp proportional(budget, weights, total) do
    {shares, floored_total} =
      weights
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {weight, index}, sum ->
        exact = budget * max(weight, 0) / total
        floored = trunc(exact)
        {{index, floored, exact - floored}, sum + floored}
      end)

    if floored_total >= budget do
      Enum.map(shares, &elem(&1, 1))
    else
      distribute_remainder(shares, budget - floored_total)
    end
  end

  defp distribute_remainder(shares, remainder) do
    # Largest fractional part first, position as the tiebreak so the result is
    # a pure function of the input rather than of map ordering.
    winners =
      shares
      |> Enum.sort_by(fn {index, _floored, frac} -> {-frac, index} end)
      |> Enum.take(remainder)
      |> MapSet.new(fn {index, _floored, _frac} -> index end)

    Enum.map(shares, fn {index, floored, _frac} ->
      if MapSet.member?(winners, index), do: floored + 1, else: floored
    end)
  end

  defp even(budget, count) do
    base = div(budget, count)
    remainder = rem(budget, count)

    for index <- 0..(count - 1), do: base + if(index < remainder, do: 1, else: 0)
  end
end
