defmodule Ixway.Client.PayloadTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Annotations

  @moduletag obligation: "client.annotations"
  @common [trace_id: String.duplicate("A", 32), name: "review", idempotency_key: "review-1"]
  @feedback @common ++ [source_kind: "human"]
  @outcome @feedback ++ [rubric_name: "done", rubric_version: "1"]
  @artifact @common ++ [kind: "text"]

  @tag scenario: "identity"
  test "normalizes mixed-case identifiers and rejects zero, malformed and unknown inputs" do
    for {key, bytes} <- [trace_id: 32, span_id: 16, content_sha256: 64] do
      valid = String.duplicate("aB", div(bytes, 2))
      assert {:ok, payload} = Annotations.artifact_payload(Keyword.put(@artifact, key, valid))
      assert payload[Atom.to_string(key)] == String.downcase(valid)

      for invalid <- ["a", String.duplicate("0", bytes), String.duplicate("g", bytes)] do
        assert {:error, {^key, :invalid}} =
                 Annotations.artifact_payload(Keyword.put(@artifact, key, invalid))
      end
    end

    assert {:error, {:content, :unknown}} = Annotations.artifact_payload(content: "body")
    assert {:error, {:options, :invalid}} = Annotations.artifact_payload(%{})
  end

  @tag scenario: "strings"
  test "applies byte limits to required and optional strings without truncating" do
    name = String.duplicate("é", 127) <> "x"
    uri = String.duplicate("x", 4096)

    assert {:ok, %{"name" => ^name, "uri" => ^uri}} =
             Annotations.artifact_payload(Keyword.merge(@artifact, name: name, uri: uri))

    for {key, value, reason} <- [
          {:name, name <> "x", :too_large},
          {:name, "", :required},
          {:uri, uri <> "x", :too_large},
          {:uri, false, :invalid}
        ] do
      assert {:error, {^key, ^reason}} =
               Annotations.artifact_payload(Keyword.put(@artifact, key, value))
    end
  end

  @tag scenario: "outcomes"
  test "keeps false and zero distinct from missing data and bounds encoded values" do
    assert {:error, {:value, :required}} = Annotations.outcome_payload(@outcome)
    assert {:error, {:eligible, :required}} = Annotations.outcome_payload(@outcome ++ [value: 0])

    assert {:error, {:eligible, :invalid}} =
             Annotations.outcome_payload(@outcome ++ [value: 0, eligible: 0])

    options = @outcome ++ [eligible: false]

    for value <- [0, false, String.duplicate("x", 4096), [String.duplicate("x", 16_380)]] do
      assert {:ok, %{"value" => ^value, "eligible" => false}} =
               Annotations.outcome_payload(options ++ [value: value])
    end

    for value <- [String.duplicate("x", 4097), [String.duplicate("x", 16_381)]] do
      assert {:error, {:value, :too_large}} =
               Annotations.outcome_payload(options ++ [value: value])
    end

    assert {:error, {:value, :invalid}} = Annotations.outcome_payload(options ++ [value: nil])

    for metadata <- [[], %{"pid" => self()}] do
      assert {:error, {:metadata, :invalid}} =
               Annotations.artifact_payload(@artifact ++ [metadata: metadata])
    end
  end

  @tag scenario: "feedback"
  test "preserves score precision and timestamp offsets and rejects partial parses" do
    time = "2026-08-01T01:00:00+01:00"

    for score <- [0, 0.5, "1.00"] do
      assert {:ok, %{"score" => ^score, "observed_at" => ^time}} =
               Annotations.feedback_payload(@feedback ++ [score: score, observed_at: time])
    end

    assert {:ok, %{"observed_at" => "2026-08-01T00:00:00Z"}} =
             Annotations.feedback_payload(@feedback ++ [observed_at: ~U[2026-08-01 00:00:00Z]])

    for {key, value} <- [
          score: "2x",
          score: false,
          observed_at: time <> "x",
          observed_at: 0,
          source_kind: 1
        ] do
      assert {:error, {^key, :invalid}} =
               Annotations.feedback_payload(Keyword.put(@feedback, key, value))
    end
  end
end
