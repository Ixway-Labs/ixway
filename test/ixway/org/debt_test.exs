defmodule Ixway.Org.DebtTest do
  @moduledoc """
  `Ixway.Org.debt/2` is `Ixway.Intel.InferenceDebt.report/1` cut to a
  scope: a recurring task's occurrences are counted for a person only
  through the turns that person's requests introduced, a scope with no
  turns is withheld rather than zero, and nothing here prices or gates
  anything the report did not (ADR-0042).
  """

  use Ixway.DataCase, async: false

  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  setup do
    corpus = WorkforceCorpus.seed()
    # Ann's two turns and Bob's one open with the same request.
    WorkforceCorpus.recur!([corpus.turns.t1, corpus.turns.t2, corpus.turns.t3])
    %{corpus: corpus}
  end

  # One session can repeat itself; the scope tests below are about the cut,
  # so a single person's single session still counts.
  defp debt(filter, opts), do: Org.debt(filter, Keyword.put(opts, :min_sessions, 1))

  defp filter(clauses) do
    Enum.reduce(clauses, Filter.new(:requests), &Filter.put(&2, &1))
    |> Map.put(:time_range, %{window: :day, from: nil, to: nil})
  end

  test "a recurring task is counted per scope through the requests that introduced its turns", %{
    corpus: c
  } do
    org = debt(filter([]), min_occurrences: 1)
    assert org.available?
    # The bot's turn is examined too; it simply does not recur.
    assert org.turns_examined == 4
    assert [%{occurrences: 3, sessions: 2}] = org.recommendations

    ann = debt(filter([{:principal, :eq, c.ann.id}]), min_occurrences: 1)
    assert [%{occurrences: 2, sessions: 1}] = ann.recommendations

    bob = debt(filter([{:principal, :eq, c.bob.id}]), min_occurrences: 1)
    assert [%{occurrences: 1, sessions: 1}] = bob.recommendations

    platform = debt(filter([{:org_unit, :eq, c.platform.id}]), min_occurrences: 1)
    assert [%{occurrences: 2}] = platform.recommendations

    engineering = debt(filter([{:org_unit, :eq, c.engineering.id}]), min_occurrences: 1)
    assert [%{occurrences: 3}] = engineering.recommendations

    # Nobody unattributed introduced a recurring turn.
    none = debt(filter([{:principal, :eq, Org.unattributed_value()}]), min_occurrences: 1)
    refute none.available?
    assert none.turns_examined == 0 and none.recommendations == []

    # The occurrence floor is the report's, applied after the cut: Bob's
    # single turn is below a floor of two, Ann's two are not.
    assert debt(filter([{:principal, :eq, c.bob.id}]), min_occurrences: 2).recommendations ==
             []

    assert [_one] =
             debt(filter([{:principal, :eq, c.ann.id}]), min_occurrences: 2).recommendations
  end

  test "the previous window sees nothing, and the report's window is the filter's", %{
    corpus: c
  } do
    now = c.now
    previous = Org.previous_window(filter([]), now)
    report = debt(previous, min_occurrences: 1, now: now)
    assert report.from == DateTime.add(now, -2, :day)
    assert report.to == DateTime.add(now, -1, :day)
    assert report.recommendations == []
  end

  test "the report needs no embedder: recurrence is read from the turns themselves" do
    assert Ixway.Intel.generation() == :off
    assert %{available?: true, recommendations: [_task]} = debt(filter([]), min_occurrences: 1)
  end

  test "by default one conversation repeating itself is not recurring work", %{corpus: c} do
    # Ann's two turns share one session.
    assert Org.debt(filter([{:principal, :eq, c.ann.id}]), min_occurrences: 1).recommendations ==
             []
  end
end
