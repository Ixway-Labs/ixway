defmodule Ixway.Capabilities.Projection do
  @moduledoc """
  Derives `score_pct` on the table of record, then rebuilds
  `capability_current` from it (ADR-0084 decision 1).

  Two passes, in that order, because the second reads what the first writes.

  ## Pass 1 — the percentile

  Every live row of an **enabled** source is grouped into its cohort
  `(source, benchmark_id, benchmark_version, task_class, complexity_level)`
  and given the midrank percentile of its `score_raw` within it
  (`Ixway.Capabilities.Percentile`), plus the `cohort_n` that percentile was
  taken over. A cohort of one gets `nil`, which means *not routable* rather
  than zero.

  Rows of a disabled source are left exactly as they are — stored,
  superseding, inert. Disabling a source removes its influence at the next
  rebuild without deleting a row, which is the whole point of the switch.

  ## Pass 2 — the projection

  One row per `(model_ref, task_class, complexity_level)`:

    * `score` — the trust-weighted mean of `score_pct` **over live rows**, each
      row weighted by its source's `trust_weight`. A source that publishes
      four benchmarks in a class therefore counts four times, which is the
      grain the ADR names and is what makes `agreement` a per-*source*
      quantity rather than a per-row one.
    * `agreement` — the population standard deviation of the per-source means.
      `0.0` with one source, because one source cannot disagree with itself
      and `nil` there would read as "unknown" rather than "not applicable".
    * `confidence` — the worst of the contributing rows' confidences,
      downgraded one notch when `agreement > 0.25` or `min_sample_n < 10`.

  A row whose `score_pct` is `nil` contributes nothing — not to the mean, not
  to `n_sources`, not to the `observed_at` band. A pair whose every row is
  unranked produces no projection row at all, and the strategy then reads it
  as absent, which it is.

  The rebuild is one transaction: delete-all then insert. A reader that
  caught the table half-written would be reading a pool that never existed.
  """

  import Ecto.Query

  alias Ixway.Capabilities.{Current, Percentile, Score, Source}
  alias Ixway.Repo

  @confidence_order ["unknown", "low", "medium", "high"]

  @agreement_alarm 0.25
  @small_sample 10

  @doc """
  Recomputes percentiles and rebuilds the projection. Returns what it wrote.
  """
  @spec rebuild() :: {:ok, %{ranked: non_neg_integer(), projected: non_neg_integer()}}
  def rebuild do
    enabled = enabled_sources()
    ranked = rank_cohorts(Map.keys(enabled))
    projected = project(enabled)

    {:ok, %{ranked: ranked, projected: projected}}
  end

  @doc "Enabled sources by name, mapped to their trust weight."
  @spec enabled_sources() :: %{String.t() => float()}
  def enabled_sources do
    Repo.all(from s in Source, where: s.enabled == true, select: {s.name, s.trust_weight})
    |> Map.new()
  end

  ## Pass 1

  defp rank_cohorts([]), do: 0

  defp rank_cohorts(sources) do
    live(sources)
    |> Repo.all()
    |> Enum.group_by(&cohort_key/1)
    |> Enum.reduce(0, fn {_cohort, rows}, written -> written + write_cohort(rows) end)
  end

  defp live(sources) do
    from s in Score,
      where: is_nil(s.superseded_at) and s.source in ^sources,
      select: %{
        id: s.id,
        source: s.source,
        benchmark_id: s.benchmark_id,
        benchmark_version: s.benchmark_version,
        task_class: s.task_class,
        complexity_level: s.complexity_level,
        model_ref: s.model_ref,
        score_raw: s.score_raw,
        score_pct: s.score_pct,
        sample_n: s.sample_n,
        confidence: s.confidence,
        observed_at: s.observed_at
      }
  end

  defp cohort_key(row) do
    {row.source, row.benchmark_id, row.benchmark_version, row.task_class, row.complexity_level}
  end

  defp write_cohort(rows) do
    n = length(rows)
    percentiles = rows |> Enum.map(& &1.score_raw) |> Percentile.score_pct()

    rows
    |> Enum.zip(percentiles)
    |> Enum.each(fn {row, pct} ->
      Repo.update_all(from(s in Score, where: s.id == ^row.id),
        set: [score_pct: pct, cohort_n: n]
      )
    end)

    n
  end

  ## Pass 2

  defp project(enabled) when map_size(enabled) == 0 do
    Repo.delete_all(Current)
    0
  end

  defp project(enabled) do
    entries =
      enabled
      |> Map.keys()
      |> live()
      |> Repo.all()
      |> Enum.reject(&is_nil(&1.score_pct))
      |> Enum.group_by(&{&1.model_ref, &1.task_class, &1.complexity_level})
      |> Enum.map(fn {key, rows} -> entry(key, rows, enabled) end)

    {:ok, count} =
      Repo.transaction(fn ->
        Repo.delete_all(Current)
        {inserted, _returning} = insert_all(entries)
        inserted
      end)

    count
  end

  # Postgres caps a statement's parameters; a corpus of a few thousand
  # projected pairs is well inside one insert, and chunking keeps it that way
  # if a later seed widens the table by an order of magnitude.
  defp insert_all([]), do: {0, nil}

  defp insert_all(entries) do
    entries
    |> Enum.chunk_every(500)
    |> Enum.reduce({0, nil}, fn chunk, {total, _} ->
      {inserted, returning} = Repo.insert_all(Current, chunk)
      {total + inserted, returning}
    end)
  end

  defp entry({model_ref, task_class, complexity_level}, rows, enabled) do
    now = DateTime.utc_now()
    by_source = Enum.group_by(rows, & &1.source)
    source_names = by_source |> Map.keys() |> Enum.sort()
    source_means = Enum.map(source_names, fn name -> mean(by_source[name], & &1.score_pct) end)
    min_sample_n = rows |> Enum.map(& &1.sample_n) |> Enum.reject(&is_nil/1) |> min_or_nil()
    agreement = population_stddev(source_means)

    %{
      id: Ecto.UUID.generate(),
      model_ref: model_ref,
      task_class: task_class,
      complexity_level: complexity_level,
      score: weighted_mean(rows, enabled),
      n_sources: length(source_names),
      sources: source_names,
      agreement: agreement,
      oldest_observed_at: rows |> Enum.map(& &1.observed_at) |> Enum.min(DateTime),
      newest_observed_at: rows |> Enum.map(& &1.observed_at) |> Enum.max(DateTime),
      min_sample_n: min_sample_n,
      confidence: confidence(rows, agreement, min_sample_n),
      stratified: complexity_level != "unstratified",
      inserted_at: now,
      updated_at: now
    }
  end

  defp weighted_mean(rows, enabled) do
    {total, weight} =
      Enum.reduce(rows, {0.0, 0.0}, fn row, {total, weight} ->
        w = Map.get(enabled, row.source, 1.0)
        {total + w * row.score_pct, weight + w}
      end)

    if weight == 0.0, do: 0.0, else: total / weight
  end

  defp mean([], _fun), do: 0.0

  defp mean(rows, fun), do: Enum.reduce(rows, 0.0, &(&2 + fun.(&1))) / length(rows)

  # Population, not sample: these are *the* sources that spoke, not a draw
  # from a population of sources, and the n-1 correction would make two
  # sources disagreeing by 0.1 look like 0.14.
  defp population_stddev([_only_one]), do: 0.0

  defp population_stddev(values) do
    n = length(values)
    avg = Enum.sum(values) / n
    variance = Enum.reduce(values, 0.0, fn value, acc -> acc + :math.pow(value - avg, 2) end) / n
    :math.sqrt(variance)
  end

  defp min_or_nil([]), do: nil
  defp min_or_nil(values), do: Enum.min(values)

  defp confidence(rows, agreement, min_sample_n) do
    rows
    |> Enum.map(& &1.confidence)
    |> worst()
    |> downgrade_if(agreement > @agreement_alarm or small_sample?(min_sample_n))
  end

  defp small_sample?(nil), do: false
  defp small_sample?(sample_n), do: sample_n < @small_sample

  defp worst(confidences) do
    confidences
    |> Enum.map(&rank_confidence/1)
    |> Enum.min()
    |> then(&Enum.at(@confidence_order, &1))
  end

  defp rank_confidence(confidence) do
    case Enum.find_index(@confidence_order, &(&1 == confidence)) do
      nil -> 0
      index -> index
    end
  end

  defp downgrade_if(confidence, false), do: confidence

  defp downgrade_if(confidence, true) do
    Enum.at(@confidence_order, max(rank_confidence(confidence) - 1, 0))
  end
end
