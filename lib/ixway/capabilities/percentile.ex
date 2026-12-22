defmodule Ixway.Capabilities.Percentile do
  @moduledoc """
  Midrank percentile within a cohort — the only comparison ADR-0084 decision 2
  allows across sources.

  A pass rate, an Elo, a 50% time horizon in minutes and a 0–100 index are
  different units over different populations, and mixing them without a rank
  step is arithmetic on nonsense. So a row enters the table as `score_raw` in
  its own `score_unit` and leaves as a rank among the live rows of its cohort
  `(source, benchmark_id, benchmark_version, task_class, complexity_level)`:

      (below + (equal - 1) / 2) / (n - 1)

  A unique best is `1.0`, a unique worst `0.0`, ties share the midpoint of the
  band they occupy, and **a cohort of one has no percentile at all** — `nil`,
  which the projection reads as "not routable" rather than as zero. A rank
  over one model is not a claim; `cohort_n` travels with the number
  everywhere so a rank over six is not read as a rank over sixty.

  The whole module is pure and is what the ADR calls "unit-tested".
  """

  @doc """
  The midrank percentile of each score, positionally, over the whole list.

  Returns `nil` for every entry when fewer than two scores are given: with
  `n == 1` the denominator is zero, and the honest answer is that the cohort
  cannot rank anything.
  """
  @spec score_pct(scores :: [number()]) :: [float() | nil]
  def score_pct(scores) when is_list(scores) do
    n = length(scores)

    if n < 2 do
      Enum.map(scores, fn _score -> nil end)
    else
      rank(scores, n)
    end
  end

  # One pass to count each distinct value, then a lookup per element, rather
  # than an O(n²) scan per element: a cohort is every model a publisher has
  # ever measured on one benchmark, which is hundreds of rows on the larger
  # Epoch files.
  defp rank(scores, n) do
    counts = Enum.frequencies(scores)

    below =
      counts
      |> Map.keys()
      |> Enum.sort()
      |> Enum.reduce({%{}, 0}, fn value, {acc, seen} ->
        {Map.put(acc, value, seen), seen + Map.fetch!(counts, value)}
      end)
      |> elem(0)

    Enum.map(scores, fn score ->
      equal = Map.fetch!(counts, score)
      (Map.fetch!(below, score) + (equal - 1) / 2) / (n - 1)
    end)
  end
end
