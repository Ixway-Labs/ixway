defmodule Ixway.Observe.Routing.Escalation.VerdictTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.Routing.Escalation.{Labels, Quality, Verdict}

  test "the categorical vocabulary excludes lifecycle states and matches storage" do
    assert Verdict.values() == ["adequate", "escalate", "unknown"]

    %{rows: [[definition]]} =
      Repo.query!("""
      SELECT pg_get_constraintdef(oid)
      FROM pg_constraint
      WHERE conrelid = 'escalation_judgments'::regclass
        AND conname = 'escalation_verdict'
      """)

    stored = Regex.scan(~r/'([^']+)'/, definition, capture: :all_but_first) |> List.flatten()
    assert Enum.sort(stored) == Enum.sort(Verdict.values() ++ ["pending", "excluded", "error"])

    for state <- ["pending", "excluded", "error"] do
      assert_raise ArgumentError, fn -> Labels.normalize!(%{Ecto.UUID.generate() => state}) end
    end
  end

  test "labels and the confusion matrix accept exactly the categorical values" do
    labels = Map.new(Verdict.values(), &{Ecto.UUID.generate(), &1})
    rows = Enum.map(labels, fn {id, verdict} -> %{request_id: id, verdict: verdict} end)
    result = Quality.run(rows, labels)
    assert result.agreed == length(Verdict.values())
    assert Enum.sort(Map.keys(result.confusion)) == Enum.sort(Verdict.values())
  end
end
