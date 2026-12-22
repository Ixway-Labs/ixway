defmodule Ixway.Observe.Routing.Escalation.QualityTest do
  use ExUnit.Case, async: true
  alias Ixway.Observe.Routing.Escalation.{Labels, Quality}

  test "expected abstention is ordinary ground truth and escalation is an error" do
    id = Ecto.UUID.generate()
    result = Quality.run([%{request_id: id, verdict: "escalate"}], %{id => "unknown"})
    assert result.disagreed == 1
    assert result.confusion["unknown"]["escalate"] == 1
    assert result.incorrect_non_abstention == 1
    assert result.held_out.status == :insufficient_evidence
  end

  test "duplicate JSON keys are rejected before maps can discard them" do
    id = Ecto.UUID.generate()

    assert_raise ArgumentError, ~r/duplicate/, fn ->
      Labels.decode!(~s({"#{id}":"adequate","#{id}":"escalate"}))
    end
  end

  test "all nine confusion cells count, while pending/error/excluded remain separate" do
    pairs =
      for expected <- ["adequate", "escalate", "unknown"],
          predicted <- ["adequate", "escalate", "unknown"],
          do: {expected, predicted}

    triples =
      Enum.map(pairs, fn {expected, predicted} -> {Ecto.UUID.generate(), expected, predicted} end)

    rows = Enum.map(triples, fn {id, _, verdict} -> %{request_id: id, verdict: verdict} end)

    statuses =
      Enum.map(
        ["pending", "error", "excluded"],
        &%{request_id: Ecto.UUID.generate(), verdict: &1}
      )

    labels = Map.new(triples, fn {id, expected, _} -> {id, expected} end)
    labels = Enum.reduce(statuses, labels, &Map.put(&2, &1.request_id, "unknown"))

    result =
      Quality.run(
        rows ++ statuses ++ [%{request_id: Ecto.UUID.generate(), verdict: "adequate"}],
        labels
      )

    assert result.labeled == 12
    assert result.evaluated_labeled == 9
    assert result.unlabeled == 1
    assert result.agreed == 3
    assert result.disagreed == 6

    assert Enum.all?(result.confusion, fn {_, predictions} ->
             Enum.all?(predictions, fn {_, n} -> n == 1 end)
           end)

    assert result.false_escalation == 1
    assert result.missed_escalation == 2
    assert result.missed_decisive_escalation == 1
    assert result.expected_escalate_evaluated == 3
    assert result.missed_escalation_rate == 2 / 3
    assert result.correct_abstention == 1
    assert result.incorrect_abstention == 2
    assert result.incorrect_non_abstention == 2
    assert result.statuses == %{"pending" => 1, "error" => 1, "excluded" => 1}
    assert result.held_out.evaluated_labeled == 0
  end

  test "held-out evidence requires independent confirmed provenance and counts actual sessions" do
    key = Ecto.UUID.generate()

    sources =
      for session <- ["same", "same", "different", "pending", "dependent", "tuning"],
          do: %{id: Ecto.UUID.generate(), session_id: session, virtual_key_id: key}

    entries = Enum.map(sources, &entry/1)
    entries = List.update_at(entries, 3, &Map.put(&1, "adjudication", "pending"))
    entries = List.update_at(entries, 4, &put_in(&1, ["provenance", "independent"], false))
    entries = List.update_at(entries, 5, &Map.put(&1, "split", "tuning"))
    labels = document(entries) |> Labels.normalize!()

    rows =
      Enum.with_index(sources, fn source, i ->
        %{
          request_id: source.id,
          generation: "frozen",
          verdict: if(i == 1, do: "escalate", else: "adequate")
        }
      end)

    result = Quality.run(rows, labels, sources)
    assert result.held_out.evaluated_labeled == 3
    assert result.held_out.sessions.evaluated == 2
    assert result.held_out.sessions.with_any_error == 1
    assert result.held_out.sessions.any_error_rate == 0.5
    assert_in_delta result.held_out.sessions.any_error_rate_wilson_95.lower, 0.0945312, 0.000001
    assert_in_delta result.held_out.sessions.any_error_rate_wilson_95.upper, 0.9054688, 0.000001
    assert result.held_out.status == :insufficient_evidence
  end

  test "ownership and split leakage are validated against all actual sources" do
    source = %{
      id: Ecto.UUID.generate(),
      session_id: "actual",
      virtual_key_id: Ecto.UUID.generate()
    }

    other = %{source | id: Ecto.UUID.generate()}

    labels =
      document([entry(source), entry(other) |> Map.put("split", "tuning")]) |> Labels.normalize!()

    assert_raise ArgumentError, ~r/split leakage/, fn ->
      Labels.validate_sources!(labels, [source, other])
    end

    forged = document([entry(source) |> Map.put("session_id", "invented")]) |> Labels.normalize!()

    assert_raise ArgumentError, ~r/ownership mismatch/, fn ->
      Labels.validate_sources!(forged, [source])
    end

    assert_raise ArgumentError, ~r/missing/, fn -> Labels.validate_sources!(labels, [source]) end
  end

  test "generation changes and duplicate entries invalidate held-out comparisons" do
    source = %{id: Ecto.UUID.generate(), session_id: "session", virtual_key_id: nil}
    labels = document([entry(source)]) |> Labels.normalize!()

    assert_raise ArgumentError, ~r/generation mismatch/, fn ->
      Quality.run([%{request_id: source.id, generation: "tuned", verdict: "adequate"}], labels, [
        source
      ])
    end

    assert_raise ArgumentError, ~r/duplicate label/, fn ->
      document([entry(source), entry(source)]) |> Labels.normalize!()
    end

    assert_raise ArgumentError, ~r/invalid independent/, fn ->
      document([entry(source) |> Map.delete("provenance")]) |> Labels.normalize!()
    end
  end

  test "empty evidence has no interval or automatic readiness pass" do
    result = Quality.run([], %{})
    assert result.sessions.any_error_rate_wilson_95 == nil
    assert result.label_coverage == nil
    assert result.held_out.status == :insufficient_evidence
  end

  test "noncanonical UUID aliases cannot evade duplicate label checks" do
    id = "abcdef12-1234-4123-8123-123456abcdef"

    assert_raise ArgumentError, ~r/invalid independent labels/, fn ->
      Labels.decode!(Jason.encode!(%{id => "adequate", String.upcase(id) => "escalate"}))
    end
  end

  defp entry(source) do
    %{
      "request_id" => source.id,
      "session_id" => source.session_id,
      "virtual_key_id" => source.virtual_key_id,
      "verdict" => "adequate",
      "split" => "held_out",
      "adjudication" => "confirmed",
      "provenance" => %{
        "reviewer" => "independent-reviewer",
        "evidence_ref" => "fixture:verified-answer",
        "independent" => true
      }
    }
  end

  defp document(entries),
    do: %{
      "schema_version" => 1,
      "policy_generation" => "frozen",
      "rubric_version" => "answer-quality@1",
      "labels" => entries
    }
end
