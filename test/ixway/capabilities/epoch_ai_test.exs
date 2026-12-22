defmodule Ixway.Capabilities.Source.EpochAITest do
  @moduledoc """
  The Epoch adapter, against a real zip built from rows cut verbatim out of
  the published archive (`Ixway.CapabilityFixtures`).

  `async: false` — resolution reads `Ixway.Gateway.Capability`'s node-global
  ETS descriptors, which this module writes to make a model "known".
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Aliases, ModelAlias, Score}
  alias Ixway.Capabilities.Source.EpochAI
  alias Ixway.CapabilityFixtures
  alias Ixway.Gateway.Capability

  # A pool wide enough that every fixture file writes rows. `claude-haiku-4-5`
  # is here and `claude-haiku-4-5-20251001` deliberately is not: that pair is
  # what makes the date-suffix case a *proposal* rather than a match.
  @pool [
    "claude-opus-5",
    "claude-sonnet-5",
    "claude-fable-5-1",
    "claude-fable-5",
    "claude-haiku-4-5",
    "claude-3-7-sonnet-20250219",
    "gpt-5.5",
    "gpt-5.4-2026-03-05",
    "gemini-3.1-pro-preview",
    "gemini-2.5-pro-exp-03-25",
    "o3-mini-2025-01-31",
    "o1-2024-12-17",
    "QwQ-32B"
  ]

  setup do
    Capability.reset()
    Enum.each(@pool, &Capability.put("cloud", &1, [:completion], :declared, :frontier))
    on_exit(&Capability.reset/0)
    :ok
  end

  describe "the declared mapping" do
    test "every benchmark names a class this table knows" do
      classes = Capabilities.task_classes()

      for benchmark <- EpochAI.benchmarks() do
        assert benchmark.task_class in classes,
               "#{benchmark.benchmark_id} declares an unknown class"
      end
    end

    test "benchmark ids are unique, so one file's several columns cannot collide" do
      ids = Enum.map(EpochAI.benchmarks(), & &1.benchmark_id)
      assert length(ids) == length(Enum.uniq(ids))
    end

    test "LiveBench contributes four classes from one file" do
      livebench = Enum.filter(EpochAI.benchmarks(), &(&1.file == "live_bench_external.csv"))

      assert length(livebench) == 4

      assert Enum.map(livebench, & &1.task_class) |> Enum.sort() ==
               ~w(code_synthesis instruction_following prose_docs reasoning_analysis)
    end
  end

  describe "ingest/1" do
    test "rejects a benchmark CSV that expands past the entry limit" do
      files =
        Map.put(CapabilityFixtures.files(), "gpqa_diamond.csv", :binary.copy("a", 1_048_577))

      assert {:error, {:bad_zip, {:entry_too_large, "gpqa_diamond.csv"}}} =
               CapabilityFixtures.with_zip(files, &EpochAI.ingest(file: &1))

      refute Repo.exists?(Score)
    end

    test "leaves unrelated entries unexpanded" do
      files = Map.put(CapabilityFixtures.files(), "unused.csv", :binary.copy("a", 1_048_577))

      assert {:ok, %{inserted: inserted}} =
               CapabilityFixtures.with_zip(files, &EpochAI.ingest(file: &1))

      assert inserted > 0
    end

    test "writes rows for the benchmarks the zip actually carries" do
      {:ok, summary} = ingest()

      assert summary.inserted > 0
      assert "gpqa_diamond" in summary.benchmarks
      assert "livebench_coding" in summary.benchmarks
    end

    test "drops a declared benchmark whose file is absent, and names it" do
      {:ok, summary} = ingest()

      dropped = Enum.map(summary.dropped, & &1.benchmark_id)
      # The fixture deliberately omits most of the archive.
      assert "aider_polyglot" in dropped
      assert "hle" in dropped
      assert Enum.all?(summary.dropped, &(&1.reason == :missing_file))
    end

    test "drops a benchmark whose score column has been renamed" do
      renamed =
        CapabilityFixtures.file("gpqa_diamond.csv")
        |> String.replace("Best score (across scorers)", "Best score", global: false)

      files = Map.put(CapabilityFixtures.files(), "gpqa_diamond.csv", renamed)

      {:ok, summary} =
        CapabilityFixtures.with_zip(files, fn path -> EpochAI.ingest(file: path) end)

      assert %{benchmark_id: "gpqa_diamond", reason: :missing_column} in summary.dropped
      refute "gpqa_diamond" in summary.benchmarks
    end

    test "an exact label with no suffix carries an empty variant" do
      {:ok, _} = ingest()

      assert %Score{variant: "", model_ref: "claude-opus-5"} =
               Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")
    end

    test "an effort suffix becomes the variant, not part of the model id" do
      {:ok, _} = ingest()

      assert %Score{model_ref: "claude-sonnet-5", variant: "max"} =
               Repo.get_by(Score, model_ref: "claude-sonnet-5", benchmark_id: "gpqa_diamond")
    end

    test "a hyphen-heavy id keeps every hyphen" do
      {:ok, _} = ingest()

      assert %Score{model_ref: "claude-fable-5-1", variant: "medium"} =
               Repo.get_by(Score, model_ref: "claude-fable-5-1", benchmark_id: "frontiercode")
    end

    test "a date-suffixed label is proposed and never scored" do
      {:ok, summary} = ingest()

      assert %ModelAlias{model_ref: "claude-haiku-4-5", match_method: "proposed_fuzzy"} =
               Aliases.get("epoch_ai", "claude-haiku-4-5-20251001")

      assert summary.proposed >= 1
      # The candidate carries a model_ref and still writes no score row.
      refute Repo.exists?(from s in Score, where: s.model_ref == "claude-haiku-4-5")
    end

    test "a promoted label does get scored on the next ingest" do
      {:ok, _} = Aliases.map("epoch_ai", "claude-haiku-4-5-20251001", "claude-haiku-4-5", "test")
      {:ok, _} = ingest()

      assert Repo.exists?(from s in Score, where: s.model_ref == "claude-haiku-4-5")

      assert %ModelAlias{match_method: "operator_mapped"} =
               Aliases.get("epoch_ai", "claude-haiku-4-5-20251001")
    end

    test "an unresolved label is listed rather than dropped silently" do
      {:ok, summary} = ingest()

      assert summary.unresolved > 0
      assert Enum.all?(summary.unresolved_labels, &is_binary/1)

      assert Enum.any?(summary.unresolved_labels, fn label ->
               match?(%ModelAlias{model_ref: nil}, Aliases.get("epoch_ai", label))
             end)
    end

    test "provenance follows the filename Epoch published under" do
      {:ok, _} = ingest()

      assert %Score{provenance: "measured_external"} =
               Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")

      assert %Score{provenance: "vendor_reported"} =
               Repo.get_by(Score, model_ref: "claude-sonnet-5", benchmark_id: "deepswe")
    end

    test "Epoch's own runs are CC BY; republished external rows keep their publishers' terms" do
      {:ok, _} = ingest()

      assert %Score{license: "CC-BY-4.0"} =
               Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")

      assert %Score{license: "Publisher's terms (republished by Epoch AI)"} =
               Repo.get_by(Score, model_ref: "claude-sonnet-5", benchmark_id: "deepswe")

      assert EpochAI.descriptor().attribution_text =~ "keep their publishers' terms"
    end

    test "every row is unstratified, because Epoch labelled no item by difficulty" do
      {:ok, _} = ingest()

      assert Repo.all(from s in Score, select: s.complexity_level) |> Enum.uniq() ==
               ["unstratified"]
    end

    test "a harness column reaches the row when the benchmark declares one" do
      {:ok, _} = ingest()

      # Terminal-Bench publishes the agent beside the model, and the same
      # model scores materially differently under two of them — a row without
      # one records a claim about a *pair* as a claim about a model.
      assert %Score{harness: "harness-epsilon"} =
               Repo.get_by(Score, model_ref: "gpt-5.4-2026-03-05", benchmark_id: "terminal_bench")

      # A benchmark that declares no harness column leaves the field null
      # rather than inventing one.
      assert %Score{harness: nil} =
               Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")
    end

    test "a version column reaches benchmark_version, and the zip date fills in otherwise" do
      {:ok, _} = ingest(zip_date: ~D[2026-09-05])

      livebench = Repo.one(from s in Score, where: s.benchmark_id == "livebench_coding", limit: 1)
      assert livebench.benchmark_version == "LiveBench-2024-11-25"

      gpqa = Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")
      # `gpqa_diamond.csv` carries `Started at`, so its version falls back to
      # the zip date while its `observed_at` does not.
      assert gpqa.benchmark_version == "2026-09-05"
      assert DateTime.to_date(gpqa.observed_at) == ~D[2026-08-06]
    end

    test "two harnesses on one date fold to the best score rather than colliding" do
      {:ok, _} = ingest()

      # The fixture carries `gpt-5.5_unknown` twice on 2026-05-14 under two
      # agents; `harness` is not part of the ADR's grain, so they would
      # otherwise violate the unique index.
      terminal = Repo.all(from s in Score, where: s.benchmark_id == "terminal_bench")
      grains = Enum.map(terminal, &{&1.model_ref, &1.variant, &1.observed_at})

      assert length(grains) == length(Enum.uniq(grains))
    end

    test "re-ingesting the same archive inserts nothing new" do
      {:ok, first} = ingest()
      {:ok, second} = ingest()

      assert second.inserted == 0
      assert second.superseded == 0
      assert Repo.aggregate(Score, :count) == first.inserted
    end

    test "a later observation supersedes the earlier one for the same grain" do
      {:ok, _} = ingest()
      original = Repo.get_by(Score, model_ref: "claude-opus-5", benchmark_id: "gpqa_diamond")

      # Same grain but a day later: what an operator gets from tomorrow's zip.
      later =
        CapabilityFixtures.file("gpqa_diamond.csv")
        |> String.replace("2026-08-06T22:21:07.000Z", newer_stamp())

      files = Map.put(CapabilityFixtures.files(), "gpqa_diamond.csv", later)
      {:ok, _} = CapabilityFixtures.with_zip(files, &EpochAI.ingest(file: &1))

      assert Repo.get(Score, original.id).superseded_at != nil
      assert Repo.aggregate(from(s in Score, where: is_nil(s.superseded_at)), :count) > 0
    end

    test "the source row lands disabled, with its licence and attribution" do
      {:ok, _} = Capabilities.seed("epoch_ai", file_opts())

      source = Capabilities.source("epoch_ai")
      refute source.enabled
      assert source.license == "CC-BY-4.0"
      assert source.attribution_text =~ "Epoch AI"
      assert source.last_sync_status == "ok"
    end
  end

  defp ingest(opts \\ []) do
    CapabilityFixtures.with_zip(fn path -> EpochAI.ingest([file: path] ++ opts) end)
  end

  defp file_opts do
    path =
      Path.join(System.tmp_dir!(), "ixway-epoch-seed-#{System.unique_integer([:positive])}.zip")

    File.write!(path, CapabilityFixtures.zip())
    on_exit(fn -> File.rm(path) end)
    [file: path]
  end

  # Anchored off now so "newer supersedes older" cannot become a claim about
  # the day the test was written.
  defp newer_stamp do
    DateTime.utc_now()
    |> DateTime.add(1, :day)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
    |> String.replace("Z", ".000Z")
  end
end
