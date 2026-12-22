defmodule IxwayWeb.WaterfallTest do
  @moduledoc """
  The turn band's geometry: Path's shape strip re-laid on the waterfall's
  own time axis, so a cell claims "this turn was running here" against the
  same origin and extent the bars are placed on. A band on a different axis
  would put a turn beside the wrong requests, silently.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.Waterfall

  @t0 ~U[2026-08-03 20:00:00.000000Z]

  defp at(seconds), do: DateTime.add(@t0, seconds, :second)

  defp request(id, agent_id, from, to) do
    %{
      id: id,
      agent_id: agent_id,
      class: "main",
      status: "ok",
      model: "m",
      requested_at: at(from),
      first_byte_at: at(from),
      completed_at: at(to),
      input_tokens: 1,
      output_tokens: 1,
      inflight: 0
    }
  end

  defp turn(attrs) do
    Map.merge(
      %{
        turn_id: Ecto.UUID.generate(),
        agent_id: "a",
        agent_kind: "main",
        labeled?: true,
        summary: "did a thing",
        reason: nil,
        activity: "fix",
        domain: "software",
        started_at: nil,
        ended_at: nil,
        requests: nil,
        billed_tokens: nil,
        calls: []
      },
      Map.new(attrs)
    )
  end

  # Two agents, ten seconds of wall clock.
  defp timeline do
    %{
      requests: [request("r1", "a", 0, 4), request("r2", "b", 5, 10)],
      lanes: [%{id: "a", kind: "main", requests: 1}, %{id: "b", kind: "subagent", requests: 1}],
      peak: 1
    }
  end

  describe "turn_band/3" do
    test "cells share the bars' origin and extent, and sit in their agent's lane" do
      x = turn(agent_id: "a", started_at: at(1), ended_at: at(4), requests: 2, billed_tokens: 10)
      y = turn(agent_id: "b", started_at: at(5), ended_at: at(5), requests: 1, billed_tokens: 3)

      assert [cx, cy] = Waterfall.turn_band([x, y], timeline())

      assert cx.turn_id == x.turn_id
      assert cx.row == 0
      assert_in_delta cx.left, 10.0, 1.0e-6
      assert_in_delta cx.width, 30.0, 1.0e-6
      assert cx.started_ms == 1_000
      assert cx.ms == 3_000

      # An instantaneous turn is still a cell — it happened — with no width
      # of its own; `focus_band/2` gives it the minimum.
      assert cy.row == 1
      assert_in_delta cy.left, 50.0, 1.0e-6
      assert cy.width == 0.0
    end

    test "a turn no request placed in time is not in the band" do
      timed = turn(started_at: at(1), ended_at: at(2), requests: 1)
      untimed = turn(started_at: nil, ended_at: nil)

      assert [%{turn_id: id}] = Waterfall.turn_band([timed, untimed], timeline())
      assert id == timed.turn_id
    end

    test "a turn whose span never completed still starts where it started" do
      open = turn(started_at: at(2), ended_at: nil, requests: 1)

      assert [cell] = Waterfall.turn_band([open], timeline())
      assert_in_delta cell.left, 20.0, 1.0e-6
      assert cell.width == 0.0
      assert cell.ms == nil
    end

    test "nothing to place is nothing, on either side" do
      assert Waterfall.turn_band([], timeline()) == []

      assert Waterfall.turn_band([turn(started_at: at(1), ended_at: at(2))], %{
               requests: [],
               lanes: []
             }) == []
    end
  end

  describe "focus_band/2" do
    test "clips to the window and drops what falls outside" do
      x = turn(agent_id: "a", started_at: at(1), ended_at: at(4), requests: 2)
      y = turn(agent_id: "b", started_at: at(6), ended_at: at(8), requests: 1)

      cells = Waterfall.turn_band([x, y], timeline())

      assert [only] = Waterfall.focus_band(cells, {20.0, 50.0})
      assert only.turn_id == x.turn_id
      # 20%..40% of the session inside a 20%..50% window: the left third.
      assert_in_delta only.left, 0.0, 1.0e-6
      assert_in_delta only.width, 66.6667, 1.0e-3
      assert only.clipped?
    end

    test "a cell too thin to see keeps a minimum width rather than vanishing" do
      instant = turn(started_at: at(5), ended_at: at(5), requests: 1)

      assert [cell] =
               Waterfall.focus_band(Waterfall.turn_band([instant], timeline()), {0.0, 100.0})

      assert cell.width > 0.0
    end
  end

  describe "ticks/3" do
    # The range selector narrows to a quarter of a percent of the session.
    # Past the hour the duration rule reads hours and minutes, so on a
    # two-hour session that window's ticks sit 3s apart and, by the rule
    # alone, all seven would read "1h 00m" — an axis with nothing on it.
    test "a zoomed axis past the hour still labels every tick apart" do
      labels = 7_200_000 |> Waterfall.ticks({50.0, 50.25}) |> Enum.map(& &1.label)

      assert labels == Enum.uniq(labels)
      assert hd(labels) == "1h 00m 00s"
    end

    test "an unzoomed axis reads by the one duration rule" do
      labels = 7_200_000 |> Waterfall.ticks() |> Enum.map(& &1.label)

      assert labels == ["0s", "20m 00s", "40m 00s", "1h 00m", "1h 20m", "1h 40m", "2h 00m"]
    end
  end

  describe "latency names" do
    test "the readout uses the shared measure names" do
      bar = %{pending?: false, complete?: true, ms: 2_000, ttft_ms: 1_500}

      assert Waterfall.headline(bar) == "Duration 2.0s"
      assert Waterfall.split_phrase(bar) =~ "TTFT 1.5s"
    end
  end

  describe "the activity palette" do
    test "every closed-axis activity has a tone, a fill, and a legend entry" do
      for activity <- ~w(explore research diagnose fix implement test review) do
        assert Waterfall.activity_swatch(activity) =~ "var(--flame-"
        assert Waterfall.activity_fill(activity) =~ "var(--flame-"
      end

      # Activities are categories: never a status colour.
      for activity <- ~w(explore research diagnose fix implement test review) do
        refute Waterfall.activity_swatch(activity) =~ ~r/error|warning|success/
        refute Waterfall.activity_fill(activity) =~ ~r/error|warning|success/
      end

      # Unlabeled is a tone of its own, not the fallback for an unknown label.
      assert Waterfall.activity_swatch(nil) != Waterfall.activity_swatch("something-new")
      assert Waterfall.activity_fill(nil) != Waterfall.activity_fill("something-new")
    end

    test "the legend lists the activities present, unlabeled last" do
      cells = [%{activity: "fix"}, %{activity: nil}, %{activity: "fix"}, %{activity: "explore"}]

      assert Waterfall.activity_legend(cells) == [
               {"explore", "explore"},
               {"fix", "fix"},
               {nil, "Unlabeled"}
             ]
    end
  end
end
