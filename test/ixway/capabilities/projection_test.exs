defmodule Ixway.Capabilities.ProjectionTest do
  @moduledoc """
  The two derivation passes: percentile within cohort, then the trust-weighted
  projection an operator can argue with.

  `async: false` — `Ixway.Capabilities.rebuild/0` warms the node-global ETS
  table, and several cases read it back.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Current, Projection, Score}
  alias Ixway.Gateway.CapabilityScores

  setup do
    CapabilityScores.reset()
    on_exit(&CapabilityScores.reset/0)
    :ok
  end

  describe "percentile pass" do
    test "ranks a cohort and records the size it was ranked over" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.5}, {"c", 0.9}])

      {:ok, %{ranked: 3}} = Projection.rebuild()

      assert pct("a") == 0.0
      assert pct("b") == 0.5
      assert pct("c") == 1.0
      assert Repo.get_by(Score, model_ref: "c").cohort_n == 3
    end

    test "a cohort of one gets no percentile and no projection row" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.7}])

      {:ok, %{projected: 0}} = Projection.rebuild()

      assert pct("a") == nil
      assert Repo.all(Current) == []
    end

    test "a disabled source is ranked by nothing and reaches nothing" do
      # Stored, superseding, inert — the whole point of the enable switch.
      seed_cohort([{"a", 0.1}, {"b", 0.9}])

      {:ok, %{ranked: 0, projected: 0}} = Projection.rebuild()

      assert pct("a") == nil
      assert Repo.all(Current) == []
    end

    test "a superseded row is not part of its cohort" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.5}, {"c", 0.9}])

      Repo.update_all(
        from(s in Score, where: s.model_ref == "c"),
        set: [superseded_at: DateTime.utc_now()]
      )

      {:ok, %{ranked: 2}} = Projection.rebuild()

      assert pct("a") == 0.0
      assert pct("b") == 1.0
    end
  end

  describe "projection" do
    test "names its parents and reports perfect agreement for one source" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}])

      {:ok, _} = Projection.rebuild()

      assert %Current{score: 1.0, n_sources: 1, sources: ["epoch_ai"], agreement: +0.0} =
               current("b")
    end

    test "weighs two sources by their trust and records their disagreement" do
      enable("epoch_ai", 1.0)
      enable("other", 3.0)

      # `b` is top of epoch's cohort (1.0) and bottom of other's (0.0).
      seed_cohort([{"a", 0.1}, {"b", 0.9}], source: "epoch_ai")
      seed_cohort([{"a", 0.9}, {"b", 0.1}], source: "other", benchmark_id: "other_bench")

      {:ok, _} = Projection.rebuild()

      row = current("b")
      assert row.n_sources == 2
      assert row.sources == ["epoch_ai", "other"]
      # (1.0 * 1.0 + 3.0 * 0.0) / 4.0
      assert_in_delta row.score, 0.25, 0.0001
      # Population stddev of [1.0, 0.0] is 0.5 — well over the alarm.
      assert_in_delta row.agreement, 0.5, 0.0001
    end

    test "poor agreement downgrades the confidence one notch" do
      enable("epoch_ai")
      enable("other")

      seed_cohort([{"a", 0.1}, {"b", 0.9}], source: "epoch_ai", confidence: "high")

      seed_cohort([{"a", 0.9}, {"b", 0.1}],
        source: "other",
        benchmark_id: "other_bench",
        confidence: "high"
      )

      {:ok, _} = Projection.rebuild()

      assert current("b").confidence == "medium"
    end

    test "a small sample downgrades the confidence one notch" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}], confidence: "medium", sample_n: 3)

      {:ok, _} = Projection.rebuild()

      row = current("b")
      assert row.min_sample_n == 3
      assert row.confidence == "low"
    end

    test "confidence is the worst of the contributing rows, not the average" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}], confidence: "high", sample_n: 500)

      seed_cohort([{"b", 0.5}, {"c", 0.6}],
        benchmark_id: "second_bench",
        confidence: "low",
        sample_n: 500
      )

      {:ok, _} = Projection.rebuild()

      assert current("b").confidence == "low"
    end

    test "stratified is false only for the unstratified level" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}], level: "involved", benchmark_id: "stratified_bench")
      seed_cohort([{"a", 0.1}, {"b", 0.9}])

      {:ok, _} = Projection.rebuild()

      assert current("b", "involved").stratified
      refute current("b").stratified
    end

    test "the rebuild replaces rather than accumulating" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}])

      {:ok, _} = Projection.rebuild()
      {:ok, _} = Projection.rebuild()

      assert length(Repo.all(Current)) == 2
    end

    test "disabling a source empties the projection without deleting a row" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}])
      {:ok, _} = Projection.rebuild()
      assert length(Repo.all(Current)) == 2

      {:ok, _} = Capabilities.enable_source("epoch_ai", false)

      assert Repo.all(Current) == []
      assert length(Repo.all(Score)) == 2
    end
  end

  describe "warm/0" do
    test "loads the projection into the request path's table" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}], confidence: "high", sample_n: 500)

      {:ok, _} = Capabilities.rebuild()

      assert {:ok, score} = CapabilityScores.lookup("b", :code_repair, :unstratified)
      assert score.score == 1.0
      assert score.confidence == :high
      assert score.n_sources == 1
      assert score.sample_n == 500
      refute score.stratified
    end

    test "a rebuild that empties the projection empties the table" do
      enable("epoch_ai")
      seed_cohort([{"a", 0.1}, {"b", 0.9}])
      {:ok, _} = Capabilities.rebuild()
      assert {:ok, _} = CapabilityScores.lookup("b", :code_repair, :unstratified)

      {:ok, _} = Capabilities.enable_source("epoch_ai", false)

      assert CapabilityScores.lookup("b", :code_repair, :unstratified) == :none
    end
  end

  ## Fixtures

  defp enable(name, trust_weight \\ 1.0) do
    {:ok, _} =
      Capabilities.ensure_source(%{
        name: name,
        display_name: name,
        trust_weight: trust_weight,
        default_provenance: "measured_external",
        license: "CC-BY-4.0",
        terms_url: nil,
        attribution_text: "credit #{name}",
        refresh_interval_s: nil
      })

    Repo.update_all(
      from(s in Ixway.Capabilities.Source, where: s.name == ^name),
      set: [enabled: true, trust_weight: trust_weight]
    )
  end

  # Anchored off `utc_now/0` even though nothing here bounds a rolling window:
  # the supersede rule compares stamps, and a literal would make a "newer wins"
  # case depend on the day the test is read.
  defp seed_cohort(models, opts \\ []) do
    now = DateTime.utc_now()

    rows =
      Enum.map(models, fn {model_ref, score_raw} ->
        %{
          id: Ecto.UUID.generate(),
          model_ref: model_ref,
          task_class: Keyword.get(opts, :task_class, "code_repair"),
          complexity_level: Keyword.get(opts, :level, "unstratified"),
          score_raw: score_raw,
          score_unit: "pass_rate",
          sample_n: Keyword.get(opts, :sample_n),
          source: Keyword.get(opts, :source, "epoch_ai"),
          provenance: "measured_external",
          benchmark_id: Keyword.get(opts, :benchmark_id, "bench"),
          benchmark_version: "v1",
          variant: "",
          source_url: "https://example.test",
          observed_at: now,
          ingested_at: now,
          confidence: Keyword.get(opts, :confidence, "medium"),
          contaminated: false,
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(Score, rows)
  end

  defp pct(model_ref), do: Repo.get_by(Score, model_ref: model_ref).score_pct

  defp current(model_ref, level \\ "unstratified") do
    Repo.get_by(Current, model_ref: model_ref, complexity_level: level)
  end
end
