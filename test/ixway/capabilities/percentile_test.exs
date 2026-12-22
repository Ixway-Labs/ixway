defmodule Ixway.Capabilities.PercentileTest do
  @moduledoc """
  ADR-0084 decision 2's arithmetic, which is the only comparison anything
  downstream is allowed to make across sources.

  Pure, so `async: true`.
  """

  use ExUnit.Case, async: true

  alias Ixway.Capabilities.Percentile

  test "a unique best is 1.0 and a unique worst is 0.0" do
    assert Percentile.score_pct([0.1, 0.5, 0.9]) == [0.0, 0.5, 1.0]
  end

  test "position is preserved, not sorted order" do
    assert Percentile.score_pct([0.9, 0.1, 0.5]) == [1.0, 0.0, 0.5]
  end

  test "ties share the midpoint of the band they occupy" do
    # Two models tied in the middle of four: they occupy ranks 1 and 2 of
    # 0..3, and the midrank of that band is 1.5 / 3 = 0.5.
    assert Percentile.score_pct([1.0, 2.0, 2.0, 3.0]) == [0.0, 0.5, 0.5, 1.0]
  end

  test "a cohort of one has no percentile at all" do
    # NULL, not zero. A rank over one model is not a claim, and the projection
    # reads nil as "not routable" rather than as "worst".
    assert Percentile.score_pct([0.42]) == [nil]
  end

  test "an empty cohort ranks nothing" do
    assert Percentile.score_pct([]) == []
  end

  test "an all-equal cohort is all 0.5 — a tie at the top is the honest reading" do
    assert Percentile.score_pct([0.8, 0.8, 0.8]) == [0.5, 0.5, 0.5]
  end

  test "a saturated cohort does not manufacture separation" do
    # The z-score failure mode midrank percentiles avoid: near the
    # ceiling, three models within one problem of each other must not read as
    # far apart. Two tied at the top share 0.75, not 1.0 and 0.5.
    assert Percentile.score_pct([0.97, 0.99, 0.99]) == [0.0, 0.75, 0.75]
  end

  test "integers rank the same as floats" do
    assert Percentile.score_pct([1, 2, 3]) == [0.0, 0.5, 1.0]
  end

  test "every entry is a float in 0..1, and a tied worst does not reach 0.0" do
    percentiles = Percentile.score_pct([3, 1, 4, 1, 5, 9, 2, 6])

    assert length(percentiles) == 8
    assert Enum.all?(percentiles, &(is_float(&1) and &1 >= 0.0 and &1 <= 1.0))
    # 9 is the unique best.
    assert Enum.max(percentiles) == 1.0
    # 1 appears twice, so the bottom of this cohort is a shared midrank rather
    # than 0.0 — which is the whole difference between a rank and a position.
    assert_in_delta Enum.min(percentiles), 0.5 / 7, 0.0001
  end
end
