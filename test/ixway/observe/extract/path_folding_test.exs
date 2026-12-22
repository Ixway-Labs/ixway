defmodule Ixway.Observe.Extract.PathFoldingTest do
  @moduledoc """
  The two rules that keep the session ledger readable: a subagent turn that
  only talked is a check-in, and one agent's run of identically labeled
  turns is one row.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Extract.Insights

  defp turn(overrides) do
    Map.merge(
      %{
        turn_id: "t-#{System.unique_integer([:positive])}",
        agent_id: "sub",
        agent_kind: "subagent",
        labeled?: true,
        summary: "Asked how it was doing.",
        activity: "converse",
        calls: [],
        products: [],
        requests: 1,
        request_ids: ["r"],
        billed_tokens: 100,
        started_at: ~U[2026-10-01 12:00:00Z],
        ended_at: ~U[2026-10-01 12:00:01Z]
      },
      Map.new(overrides)
    )
  end

  describe "check_in?/1" do
    test "a subagent turn that talked and did nothing else is a check-in" do
      assert Insights.check_in?(turn(activity: "converse"))
      assert Insights.check_in?(turn(activity: "communicate"))
    end

    test "a tool call, a product, another activity or the main agent makes it work" do
      refute Insights.check_in?(turn(calls: [%{tool_name: "Bash"}]))
      refute Insights.check_in?(turn(products: [%{kind: "commit"}]))
      refute Insights.check_in?(turn(activity: "explore"))
      refute Insights.check_in?(turn(agent_kind: "main"))
    end

    test "an unlabeled turn is not a check-in: nothing is known about it" do
      refute Insights.check_in?(turn(activity: nil, labeled?: false, summary: nil))
    end

    test "a provisional observation cannot be hidden as a completed check-in" do
      refute Insights.check_in?(turn(provisional?: true))
    end
  end

  describe "fold_repeats/1" do
    test "one agent's consecutive identical labels fold, summing what was measured" do
      [a, b, c] = for _ <- 1..3, do: turn([])

      assert [folded] = Insights.fold_repeats([a, b, c])
      assert folded.turn_id == a.turn_id
      assert folded.repeats == 3
      assert folded.turn_ids == [a.turn_id, b.turn_id, c.turn_id]
      assert folded.requests == 3
      assert folded.billed_tokens == 300
      assert folded.request_ids == ["r", "r", "r"]
      assert folded.ended_at == c.ended_at
    end

    test "a different label, a different agent or an interleaved turn breaks the run" do
      a = turn([])
      other_label = turn(summary: "Read the router.")
      other_agent = turn(agent_id: "sub-2")
      again = turn([])

      rows = Insights.fold_repeats([a, other_label, again, other_agent])

      assert Enum.map(rows, & &1.repeats) == [1, 1, 1, 1]

      assert Enum.map(rows, & &1.turn_ids) ==
               Enum.map([a, other_label, again, other_agent], &[&1.turn_id])
    end

    test "unlabeled turns never fold, and an unmeasured run stays unmeasured" do
      unlabeled = for _ <- 1..2, do: turn(labeled?: false, summary: nil)
      assert [%{repeats: 1}, %{repeats: 1}] = Insights.fold_repeats(unlabeled)

      untimed = for _ <- 1..2, do: turn(requests: nil, request_ids: nil, billed_tokens: nil)

      assert [%{repeats: 2, requests: nil, billed_tokens: nil, request_ids: nil}] =
               Insights.fold_repeats(untimed)
    end

    test "an empty path folds to nothing" do
      assert Insights.fold_repeats([]) == []
    end

    test "a provisional observation never folds into a complete label" do
      assert [%{repeats: 1}, %{repeats: 1}] =
               Insights.fold_repeats([turn(provisional?: true), turn(provisional?: false)])
    end
  end
end
