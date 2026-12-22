defmodule Ixway.Capabilities.Source.SWEBenchVerifiedTest do
  @moduledoc """
  The only source among those reviewed that produces a real complexity level.

  `async: false` — resolution reads `Ixway.Gateway.Capability`'s node-global
  ETS descriptors, which this module writes.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.Score
  alias Ixway.Capabilities.Source.SWEBenchVerified
  alias Ixway.CapabilityFixtures
  alias Ixway.Gateway.Capability

  # Four bands, and a `deep` band of three — the real proportions in miniature.
  @difficulty %{
    "t1" => "<15 min fix",
    "t2" => "<15 min fix",
    "t3" => "<15 min fix",
    "t4" => "<15 min fix",
    "t5" => "<15 min fix",
    "t6" => "<15 min fix",
    "t7" => "<15 min fix",
    "t8" => "<15 min fix",
    "t9" => "<15 min fix",
    "t10" => "<15 min fix",
    "r1" => "15 min - 1 hour",
    "r2" => "15 min - 1 hour",
    "r3" => "15 min - 1 hour",
    "r4" => "15 min - 1 hour",
    "r5" => "15 min - 1 hour",
    "r6" => "15 min - 1 hour",
    "r7" => "15 min - 1 hour",
    "r8" => "15 min - 1 hour",
    "r9" => "15 min - 1 hour",
    "r10" => "15 min - 1 hour",
    "i1" => "1-4 hours",
    "i2" => "1-4 hours",
    "d1" => ">4 hours",
    "d2" => ">4 hours",
    "d3" => ">4 hours",
    "x1" => "who knows"
  }

  setup do
    Capability.reset()
    Capability.put("cloud", "claude-opus-5", [:completion], :declared, :frontier)
    Capability.put("cloud", "claude-sonnet-5", [:completion], :declared, :standard)
    on_exit(&Capability.reset/0)
    :ok
  end

  describe "bands/1" do
    test "maps the dataset's four difficulty strings onto this table's levels" do
      bands = SWEBenchVerified.bands(@difficulty)

      assert MapSet.size(bands["trivial"]) == 10
      assert MapSet.size(bands["routine"]) == 10
      assert MapSet.size(bands["involved"]) == 2
      assert MapSet.size(bands["deep"]) == 3
    end

    test "a difficulty value the dataset does not publish is dropped, not invented" do
      bands = SWEBenchVerified.bands(@difficulty)

      refute Enum.any?(bands, fn {_level, ids} -> MapSet.member?(ids, "x1") end)
    end
  end

  describe "parse_metadata/1" do
    test "reads the model, agent and scaffold version out of the submission template" do
      yaml = """
      name: mini-swe-agent (claude-opus-5)
      oss: true
      tags:
        model:
          - claude-opus-5
        agent: mini-swe-agent
      info:
        mini-swe-agent_version: 1.14.0
      """

      assert %{
               name: "mini-swe-agent (claude-opus-5)",
               model: "claude-opus-5",
               agent: "mini-swe-agent",
               version: "1.14.0"
             } = SWEBenchVerified.parse_metadata(yaml)
    end

    test "a metadata document with no model tag yields nil rather than raising" do
      assert %{model: nil} = SWEBenchVerified.parse_metadata("name: something\noss: true\n")
    end

    test "falls back to `system` when the mini-swe-agent version is absent" do
      yaml = "tags:\n  agent: harbor\ninfo:\n  system: harbor-2.1\n"

      assert %{version: "harbor-2.1"} = SWEBenchVerified.parse_metadata(yaml)
    end
  end

  describe "ingest/1" do
    test "writes one code_repair row per (model, level) with the band's size" do
      {:ok, summary} =
        ingest([{"20260101_agent_opus", "claude-opus-5", "mini-swe-agent", solved()}])

      assert summary.inserted == 4
      assert summary.bands == %{"trivial" => 10, "routine" => 10, "involved" => 2, "deep" => 3}

      levels = Repo.all(from s in Score, select: s.complexity_level) |> Enum.sort()
      assert levels == ~w(deep involved routine trivial)

      assert Repo.all(from s in Score, select: s.task_class) |> Enum.uniq() == ["code_repair"]
    end

    test "the score is resolved-over-band, not resolved-over-500" do
      # 8 of 10 trivial, 5 of 10 routine, 1 of 2 involved, 0 of 3 deep.
      {:ok, _} = ingest([{"20260101_a", "claude-opus-5", "mini-swe-agent", solved()}])

      assert row("trivial").score_raw == 0.8
      assert row("trivial").sample_n == 10
      assert row("routine").score_raw == 0.5
      assert row("involved").score_raw == 0.5
      assert row("deep").score_raw == 0.0
      assert row("deep").sample_n == 3
    end

    test "a band under ten instances is stored honestly at low confidence" do
      {:ok, _} = ingest([{"20260101_a", "claude-opus-5", "mini-swe-agent", solved()}])

      assert row("deep").confidence == "low"
      assert row("deep").caveat =~ "3 instance"
      assert row("involved").confidence == "low"
      assert row("trivial").confidence == "medium"
      assert is_nil(row("trivial").caveat)
    end

    test "the harness names the scaffold and its version" do
      {:ok, _} = ingest([{"20260101_a", "claude-opus-5", "mini-swe-agent", solved()}])

      assert row("trivial").harness == "mini-swe-agent 1.14.0"
    end

    test "observed_at comes from the run directory's leading date" do
      {:ok, _} = ingest([{"20260214_a", "claude-opus-5", "mini-swe-agent", solved()}])

      assert DateTime.to_date(row("trivial").observed_at) == ~D[2026-02-14]
    end

    test "an undated run directory is skipped and counted, never guessed at" do
      {:ok, summary} = ingest([{"unknown_run", "claude-opus-5", "mini-swe-agent", solved()}])

      assert summary.inserted == 0
      assert [%{run: "unknown_run", reason: :undated_run}] = summary.skipped
    end

    test "a run whose model resolves to nothing is skipped and counted" do
      {:ok, summary} = ingest([{"20260101_a", "some-unknown-model", "harbor", solved()}])

      assert summary.inserted == 0
      assert [%{reason: :unresolved_model}] = summary.skipped
    end

    test "two runs of one model on one day fold to the better harness" do
      {:ok, summary} =
        ingest([
          {"20260101_weak", "claude-opus-5", "weak-agent", ["t1"]},
          {"20260101_strong", "claude-opus-5", "strong-agent", solved()}
        ])

      assert summary.inserted == 4
      assert row("trivial").score_raw == 0.8
      assert row("trivial").harness =~ "strong-agent"
    end

    test "two models produce two sets of bands" do
      {:ok, summary} =
        ingest([
          {"20260101_a", "claude-opus-5", "mini-swe-agent", solved()},
          {"20260101_b", "claude-sonnet-5", "mini-swe-agent", ["t1", "t2", "r1"]}
        ])

      assert summary.inserted == 8
      assert Repo.get_by(Score, model_ref: "claude-sonnet-5", complexity_level: "trivial")
    end

    test "re-ingesting the same archive inserts nothing new" do
      runs = [{"20260101_a", "claude-opus-5", "mini-swe-agent", solved()}]

      {:ok, _} = ingest(runs)
      {:ok, second} = ingest(runs)

      assert second.inserted == 0
      assert Repo.aggregate(Score, :count) == 4
    end

    test "the source lands disabled, and its licence names the unstated half" do
      {:ok, _} = Capabilities.ensure_source(SWEBenchVerified.descriptor())

      source = Capabilities.source("swebench_verified")
      refute source.enabled
      assert source.license =~ "inherit their upstream"
      assert source.license =~ "None stated for the submission archive"
      assert source.trust_weight == 0.8
    end
  end

  ## Fixtures

  # 8 of 10 trivial, 5 of 10 routine, 1 of 2 involved, none of 3 deep.
  defp solved do
    ~w(t1 t2 t3 t4 t5 t6 t7 t8 r1 r2 r3 r4 r5 i1)
  end

  defp ingest(runs) do
    dir = CapabilityFixtures.swebench_dir(@difficulty, runs)
    on_exit(fn -> File.rm_rf(dir) end)
    SWEBenchVerified.ingest(from: dir)
  end

  defp row(level), do: Repo.get_by(Score, model_ref: "claude-opus-5", complexity_level: level)
end
