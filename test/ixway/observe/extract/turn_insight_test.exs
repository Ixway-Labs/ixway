defmodule Ixway.Observe.Extract.TurnInsightTest do
  @moduledoc """
  The turn-insight changeset is the enforcement layer of the labeling
  contract (ADR-0030): raw LLM output goes in, only taxonomy-clean values
  come out. Categories degrade to `unknown`, keyword violations cost the
  keyword and never the row, and every row is stamped with the taxonomy
  version it was labeled under — a changed taxonomy is a detectable
  re-label, never silent drift.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.{Taxonomy, TurnInsight}

  @valid %{
    digest_hash: :crypto.hash(:sha256, "digest"),
    summary: "fixed the flaky login test",
    activity: "fix",
    domain: "software",
    keywords: ["flaky-test", "login"],
    model_id: "stub-model-v1",
    backend_id: "stub"
  }

  test "a clean label is valid and stamped with the current taxonomy version" do
    changeset = TurnInsight.changeset(%TurnInsight{}, @valid)

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :taxonomy_version) == Taxonomy.version()
    assert Ecto.Changeset.get_field(changeset, :activity) == "fix"
    assert Ecto.Changeset.get_field(changeset, :keywords) == ["flaky-test", "login"]
  end

  test "categories are normalized, and off-list values degrade to unknown" do
    changeset =
      TurnInsight.changeset(%TurnInsight{}, %{
        @valid
        | activity: " REFACTOR ",
          domain: "warp-drive"
      })

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :activity) == "refactor"
    assert Ecto.Changeset.get_field(changeset, :domain) == "unknown"
  end

  test "a non-string category degrades to unknown instead of failing the cast" do
    changeset = TurnInsight.changeset(%TurnInsight{}, %{@valid | activity: 42, domain: nil})

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :activity) == "unknown"
    assert Ecto.Changeset.get_field(changeset, :domain) == "unknown"
  end

  test "keyword violations are dropped, never the row" do
    changeset =
      TurnInsight.changeset(%TurnInsight{}, %{
        @valid
        | keywords: ["Flaky Test", "ok", String.duplicate("x", 60), "a-b-c-d", 7]
      })

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :keywords) == ["flaky-test", "ok"]
  end

  test "a non-list keyword payload becomes an empty list" do
    changeset = TurnInsight.changeset(%TurnInsight{}, %{@valid | keywords: "flaky-test"})

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :keywords) == []
  end

  test "provenance and the memo key are required" do
    changeset =
      TurnInsight.changeset(%TurnInsight{}, %{
        @valid
        | digest_hash: nil,
          summary: nil,
          model_id: nil,
          backend_id: nil
      })

    refute changeset.valid?

    for field <- [:digest_hash, :summary, :model_id, :backend_id] do
      assert Keyword.has_key?(changeset.errors, field)
    end
  end
end
