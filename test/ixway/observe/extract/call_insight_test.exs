defmodule Ixway.Observe.Extract.CallInsightTest do
  @moduledoc """
  The sampled call-level tier's row (ADR-0030, locked decision 5): a one-line
  intent label on a threshold-crossing tool call. Same identity discipline as
  turn insights, including ADR-0033's correction (ADR-0037): the digest hash
  is the whole of the row's identity, the anchoring lives in `LabeledCall`,
  and provenance is mandatory.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.{CallInsight, Taxonomy}

  @valid %{
    digest_hash: :crypto.hash(:sha256, "call digest"),
    summary: "bisecting the failing test",
    model_id: "stub-model-v1",
    backend_id: "stub"
  }

  test "a clean label is valid and stamped with the current taxonomy version" do
    changeset = CallInsight.changeset(%CallInsight{}, @valid)

    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :taxonomy_version) == Taxonomy.version()
  end

  test "the memo key, summary, and provenance are required" do
    changeset = CallInsight.changeset(%CallInsight{}, %{})

    refute changeset.valid?

    for field <- [:digest_hash, :summary, :model_id, :backend_id] do
      assert Keyword.has_key?(changeset.errors, field)
    end
  end

  # The label names no call, so an attempt to stamp one on it is dropped
  # rather than honoured. Two sources of truth for the anchor is how the
  # defect arrived at turn grain (ADR-0033) and how it survived at call grain.
  test "a call reference offered to the label is not cast" do
    changeset =
      CallInsight.changeset(%CallInsight{}, Map.put(@valid, :tool_call_id, Ecto.UUID.generate()))

    assert changeset.valid?
    refute Map.has_key?(changeset.changes, :tool_call_id)
  end
end
