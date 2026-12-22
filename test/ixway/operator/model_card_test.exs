defmodule Ixway.Operator.ModelCardTest do
  use ExUnit.Case, async: true
  alias Ixway.Operator.ModelCard

  defp row(provider, description),
    do: %{provider: provider, id: "publisher/model", extra: %{"description" => description}}

  test "a snapshot binds descriptive content to the exact provider/model" do
    card = ModelCard.from_catalogue(row(:nvidia, "Repository analysis and coding."))
    assert card["description"] == "Repository analysis and coding."
    assert card["evidence_ref"] == "llmdb:nvidia:publisher/model"
    assert "sha256:" <> hash = card["revision"]
    assert byte_size(hash) == 64
    assert ModelCard.validate!(card) == card
    assert ModelCard.from_catalogue(row("nvidia", card["description"])) == card

    refute ModelCard.from_catalogue(row(:other, card["description"]))["revision"] ==
             card["revision"]

    refute ModelCard.from_catalogue(row(:nvidia, "Different workload."))["revision"] ==
             card["revision"]

    assert Enum.sort(Map.keys(card)) == ~w(description evidence_ref revision)
  end

  test "absent, empty, malformed and invalid UTF-8 descriptions stay absent" do
    for description <- [nil, "", "  \n", %{}, ["not text"], <<255>>] do
      assert ModelCard.from_catalogue(row(:nvidia, description)) == nil
    end

    assert ModelCard.from_catalogue(%{provider: :nvidia, id: "unknown", extra: %{}}) == nil
    assert ModelCard.from_catalogue(%{provider: :nvidia, id: "unknown", extra: nil}) == nil

    for provider <- [nil, false, ""] do
      assert ModelCard.from_catalogue(row(provider, "Description without identity.")) == nil
    end
  end

  test "catalogue descriptions are bounded at a valid UTF-8 boundary" do
    card = ModelCard.from_catalogue(row(:nvidia, String.duplicate("界", 1_000)))
    assert byte_size(card["description"]) == 1_998
    assert String.valid?(card["description"])
    assert ModelCard.validate!(card) == card
  end

  test "operator snapshots must retain bounded evidence and reject unknown fields" do
    card = ModelCard.from_catalogue(row(:nvidia, "Coding."))

    for invalid <- [
          Map.delete(card, "evidence_ref"),
          Map.put(card, "revision", ""),
          Map.put(card, "description", String.duplicate("x", 2_001)),
          Map.put(card, "evidence_ref", String.duplicate("x", 513)),
          Map.put(card, "revision", String.duplicate("x", 129)),
          Map.put(card, "description", <<255>>),
          Map.put(card, "verified", true),
          "not an object"
        ] do
      assert_raise ArgumentError, fn -> ModelCard.validate!(invalid) end
    end
  end
end
