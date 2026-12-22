defmodule Ixway.Observe.Extract.WorkProductTest do
  @moduledoc """
  The work-product changeset carries ADR-0030's evidence rule: a hard kind —
  commit, deployment, test run — may only exist with deterministic or
  confirmed evidence. `source: "llm"` on a hard kind is refused here, at the
  last line of defense, whatever the reconciliation upstream did.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.WorkProduct

  @valid %{kind: "answer", source: "llm", title: "explained the failure"}

  test "a soft kind from the model alone is valid" do
    assert WorkProduct.changeset(%WorkProduct{}, @valid).valid?
  end

  test "a hard kind claimed by the model alone is refused" do
    changeset = WorkProduct.changeset(%WorkProduct{}, %{@valid | kind: "commit"})

    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :source)
  end

  test "a hard kind with deterministic or confirmed evidence is valid" do
    for source <- ["deterministic", "confirmed"] do
      changeset =
        WorkProduct.changeset(%WorkProduct{}, %{@valid | kind: "commit", source: source})

      assert changeset.valid?, "expected commit/#{source} to be valid"
    end
  end

  test "an off-list kind is refused" do
    changeset = WorkProduct.changeset(%WorkProduct{}, %{@valid | kind: "sonnet-poem"})

    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :kind)
  end

  test "an off-list source is refused" do
    changeset = WorkProduct.changeset(%WorkProduct{}, %{@valid | source: "vibes"})

    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :source)
  end

  test "kind and source are required" do
    changeset = WorkProduct.changeset(%WorkProduct{}, %{})

    refute changeset.valid?
    assert Keyword.has_key?(changeset.errors, :kind)
    assert Keyword.has_key?(changeset.errors, :source)
  end
end
