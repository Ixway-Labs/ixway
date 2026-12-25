defmodule Mix.Tasks.Ixway.Capabilities.SeedTest do
  @moduledoc """
  The ingest-then-maybe-enable flow (ADR-0084 decision 4).

  `seed/1` is what is exercised rather than `run/1`: the task's own body
  switches Oban's queues off and boots the application, which a test cannot
  usefully repeat, and the interesting part is the rule that rows land
  regardless while *influence* needs `--enable`.

  `async: false`: resolution reads `Ixway.Gateway.Capability`'s node-global ETS
  descriptors, and the rebuild writes `Ixway.Gateway.CapabilityScores`'.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Current, Score}
  alias Ixway.CapabilityFixtures
  alias Ixway.Gateway.{Capability, CapabilityScores}
  alias Mix.Tasks.Ixway.Capabilities.Seed

  @pool ~w(claude-opus-5 claude-sonnet-5 claude-fable-5-1 claude-fable-5 gpt-5.5 QwQ-32B
           gemini-2.5-pro-exp-03-25 claude-3-7-sonnet-20250219 o3-mini-2025-01-31
           o1-2024-12-17 gemini-3.1-pro-preview gpt-5.4-2026-03-05)

  setup do
    Capability.reset()
    Enum.each(@pool, &Capability.put("cloud", &1, [:completion], :declared, :frontier))
    CapabilityScores.reset()

    on_exit(fn ->
      Capability.reset()
      CapabilityScores.reset()
    end)

    :ok
  end

  test "an unknown source names the ones that exist rather than failing silently" do
    assert {:error, {:unknown_source, "nope", known}} = Seed.seed(source: "nope")
    assert "epoch_ai" in known
  end

  test "a missing --source is refused" do
    assert {:error, {:missing, "--source", _known}} = Seed.seed([])
  end

  test "a source with no file and no --fetch is refused rather than reading nothing" do
    assert {:error, :no_source_given} = Seed.seed(source: "epoch_ai")
  end

  describe "without --enable" do
    test "rows land, the source stays off, and nothing reaches routing" do
      {:ok, report} = seed()

      assert report.summary.inserted > 0
      assert Repo.aggregate(Score, :count) == report.summary.inserted

      refute report.source.enabled
      refute report.enabled_now

      # Stored, superseding, inert.
      assert Repo.all(Current) == []
      assert CapabilityScores.all() == []
    end

    test "the report carries the licence and attribution an operator has to read" do
      {:ok, report} = seed()

      assert report.source.license == "CC-BY-4.0"
      assert report.source.terms_url =~ "creativecommons.org"
      assert report.source.attribution_text =~ "Epoch AI"
    end
  end

  describe "with --enable" do
    test "the same rows reach the projection and the request path's table" do
      {:ok, report} = seed(enable: true)

      assert report.enabled_now
      assert report.source.enabled
      assert report.projection.projected > 0
      assert length(Repo.all(Current)) == report.projection.projected

      assert {:ok, score} = CapabilityScores.lookup("claude-opus-5", :code_repair, :unstratified)
      assert score.score >= 0.0 and score.score <= 1.0
    end

    test "enabling a second time does not disable it" do
      {:ok, _} = seed(enable: true)
      {:ok, report} = seed()

      assert report.source.enabled
      refute report.enabled_now
    end
  end

  test "the summary lists the unresolved labels rather than hiding them" do
    {:ok, report} = seed()

    assert report.summary.unresolved > 0
    assert length(report.summary.unresolved_labels) == report.summary.unresolved
  end

  test "a re-seed is idempotent" do
    # Rows without a date or version of their own take the seed's date, which is
    # part of what identifies a row. Fixed here, so midnight between the two
    # seeds can't make them new rows.
    date = ~D[2026-09-05]
    {:ok, first} = seed(enable: true, zip_date: date)

    assert Repo.exists?(from s in Score, where: s.benchmark_version == ^Date.to_iso8601(date))

    {:ok, second} = seed(enable: true, zip_date: date)

    assert second.summary.inserted == 0
    assert Repo.aggregate(Score, :count) == first.summary.inserted
    assert second.projection.projected == first.projection.projected
  end

  test "disabling afterwards empties the projection without deleting a row" do
    {:ok, report} = seed(enable: true)
    assert Repo.all(Current) != []

    {:ok, _} = Capabilities.enable_source("epoch_ai", false)

    assert Repo.all(Current) == []
    assert Repo.aggregate(Score, :count) == report.summary.inserted
  end

  defp seed(opts \\ []) do
    CapabilityFixtures.with_zip(fn path ->
      Seed.seed([source: "epoch_ai", file: path] ++ opts)
    end)
  end
end
