defmodule Ixway.Observe.Extract.TaxonomyTest do
  @moduledoc """
  The labeling vocabulary — two closed axes, work-product kinds, keyword
  rules — as versioned data (ADR-0030).

  Two disciplines matter more than the lists themselves. Open-list
  discipline: `other` is the model's honest "none of these fit" and is
  offered in the prompt; `unknown` is ours — the degradation target for
  anything unparseable — and is never offered; keyword violations are
  dropped, never the row rejected. And versioning discipline: the taxonomy
  is a unit of measurement (ADR-0023's rule), so the rendered lists are
  pinned to `version/0` here — editing a list without bumping the version is
  a red suite, not silent rollup drift.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.Taxonomy

  describe "normalize_keywords/1" do
    test "repairs case, whitespace, and underscores into hyphenated lowercase" do
      assert Taxonomy.normalize_keywords(["API Migration", " flaky_test "]) ==
               ["api-migration", "flaky-test"]
    end

    test "drops violations, never the batch" do
      assert Taxonomy.normalize_keywords([
               "ok",
               "über-config",
               "",
               "one two three four",
               String.duplicate("x", 33)
             ]) == ["ok"]
    end

    test "dedupes on the normalized form and caps at five" do
      assert Taxonomy.normalize_keywords(~w(a b a c d e f)) == ~w(a b c d e)
      assert Taxonomy.normalize_keywords(["API", "api"]) == ["api"]
    end

    test "non-string entries and non-list input degrade to nothing" do
      assert Taxonomy.normalize_keywords([42, nil, %{}, "fine"]) == ["fine"]
      assert Taxonomy.normalize_keywords("not a list") == []
      assert Taxonomy.normalize_keywords(nil) == []
    end
  end

  describe "category degradation" do
    test "a listed label passes through, tolerating case and whitespace" do
      assert Taxonomy.normalize_activity("fix") == "fix"
      assert Taxonomy.normalize_activity(" Fix ") == "fix"
      assert Taxonomy.normalize_domain("software") == "software"
    end

    test "other is the model's honest fallback and survives normalization" do
      assert Taxonomy.normalize_activity("other") == "other"
      assert Taxonomy.normalize_domain("other") == "other"
    end

    test "anything unlisted degrades to unknown, never a near-miss guess" do
      assert Taxonomy.normalize_activity("hacking") == "unknown"
      assert Taxonomy.normalize_domain("blockchain") == "unknown"
      assert Taxonomy.normalize_activity(nil) == "unknown"
      assert Taxonomy.normalize_activity(42) == "unknown"
    end

    test "the axes are orthogonal — a domain is not a valid activity" do
      assert Taxonomy.normalize_activity("software") == "unknown"
      assert Taxonomy.normalize_domain("fix") == "unknown"
    end
  end

  describe "the axes" do
    test "every prompt entry carries a one-line definition" do
      for entry <- Taxonomy.activities() ++ Taxonomy.domains() do
        assert is_binary(entry.definition)
        assert entry.definition != ""
        refute entry.definition =~ "\n"
      end
    end

    test "prompt entries offer other but never unknown" do
      for entries <- [Taxonomy.activities(), Taxonomy.domains()] do
        names = Enum.map(entries, & &1.name)
        assert "other" in names
        refute "unknown" in names
      end
    end

    test "valid names are the prompt entries plus unknown" do
      assert Taxonomy.activity_names() ==
               Enum.map(Taxonomy.activities(), & &1.name) ++ ["unknown"]

      assert Taxonomy.domain_names() ==
               Enum.map(Taxonomy.domains(), & &1.name) ++ ["unknown"]
    end
  end

  describe "work-product kinds" do
    test "hard kinds are exactly the ones the LLM may never invent" do
      assert Taxonomy.hard_kind?("commit")
      # v2: a pull request is a fact the producer states (ADR-0067).
      assert Taxonomy.hard_kind?("pull_request")
      assert Taxonomy.hard_kind?("test_run")
      refute Taxonomy.hard_kind?("answer")
      # document is hard/soft in the taxonomy: a detector can prove one, but
      # the LLM may also identify one — so it is not invention-proof.
      refute Taxonomy.hard_kind?("document")
      refute Taxonomy.hard_kind?("not-a-kind")
    end

    test "kind names include the open-list fallback" do
      assert "other" in Taxonomy.kind_names()
    end
  end

  describe "versioning" do
    test "the lists are pinned to the version — edit a list, bump version/0, update this fingerprint" do
      # v2 (2026-08-28): `pull_request` joined the work-product kinds — the
      # step the module's version history records.
      assert Taxonomy.version() == "ixway.taxonomy.v2"

      assert fingerprint() ==
               "e9b712ef65681216fe2fe0359ce89a335ad4dbbd2aff92f7d8e42e9110da4e53"
    end
  end

  describe "the session axes (ADR-0034)" do
    test "archetype and outcome offer `other`/nothing respectively, and never `unknown`" do
      # `other` is the model's honest "none of these fit"; `unknown` is ours,
      # the degradation target, and is never offered in a prompt.
      assert "other" in Enum.map(Taxonomy.archetypes(), & &1.name)
      refute "unknown" in Enum.map(Taxonomy.archetypes(), & &1.name)
      refute "unknown" in Enum.map(Taxonomy.outcomes(), & &1.name)

      assert "unknown" in Taxonomy.archetype_names()
      assert "unknown" in Taxonomy.outcome_names()
    end

    test "unparseable values degrade rather than raise" do
      assert Taxonomy.normalize_archetype("BUILD_OUT") == "build_out"
      assert Taxonomy.normalize_archetype("wandered off") == "unknown"
      assert Taxonomy.normalize_archetype(42) == "unknown"
      assert Taxonomy.normalize_outcome(" Delivered ") == "delivered"
      assert Taxonomy.normalize_outcome(nil) == "unknown"
    end

    # Drift is a fact about the arc, not a verdict on the result. Filing it
    # under outcome would make "wandered" read as "failed" (ADR-0034).
    test "drift is an archetype, never an outcome" do
      assert "drifted" in Taxonomy.archetype_names()
      refute "drifted" in Taxonomy.outcome_names()
    end

    # Versioned apart from the turn axes: these arrived after 3,125 turn
    # labels existed, and bumping the turn version for a list those rows
    # never used would mark every one of them stale for no change.
    test "the session lists are pinned to their own version, separate from the turn axes" do
      assert Taxonomy.version() == "ixway.taxonomy.v2"
      assert Taxonomy.session_version() == "ixway.session-taxonomy.v1"

      assert session_fingerprint() ==
               "aa531b7c364ea0a6e5835050f7a6933e1b50161885fa5135e0499c1c0ed64085"
    end
  end

  defp session_fingerprint do
    rendered =
      Enum.map_join(Taxonomy.archetypes(), "\n", &"archetype #{&1.name}: #{&1.definition}") <>
        "\n" <>
        Enum.map_join(Taxonomy.outcomes(), "\n", &"outcome #{&1.name}: #{&1.definition}")

    :crypto.hash(:sha256, rendered) |> Base.encode16(case: :lower)
  end

  defp fingerprint do
    rendered =
      Enum.map_join(Taxonomy.activities(), "\n", &"activity #{&1.name}: #{&1.definition}") <>
        "\n" <>
        Enum.map_join(Taxonomy.domains(), "\n", &"domain #{&1.name}: #{&1.definition}") <>
        "\n" <>
        Enum.map_join(
          Taxonomy.work_product_kinds(),
          "\n",
          &"kind #{&1.name} (#{&1.evidence}): #{&1.definition}"
        )

    :crypto.hash(:sha256, rendered) |> Base.encode16(case: :lower)
  end
end
