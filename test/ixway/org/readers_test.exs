defmodule Ixway.Org.ReadersTest do
  @moduledoc """
  The Workforce reads (`Ixway.Org.spend/activity/products/waste/sessions/
  adoption/coverage`) over one seeded org: each takes the page's filter,
  and the numbers conserve from the org down to a person.
  """

  use Ixway.DataCase, async: true, group: :org_fixture

  alias Ixway.Observe.Extract.{Insights, LabeledRequest, TurnInsight}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Org
  alias Ixway.Query.Filter
  alias Ixway.WorkforceCorpus

  setup do
    %{corpus: WorkforceCorpus.seed()}
  end

  defp unsummarized_label, do: Insights.unsummarized_label()

  defp filter(leaves) do
    Enum.reduce(leaves, Filter.new(:requests), &Filter.put(&2, &1))
    |> Map.put(:time_range, %{window: :day, from: nil, to: nil})
  end

  describe "spend/2 with a filter" do
    test "the org level conserves: units + unplaced + unattributed == total", %{corpus: c} do
      level = Org.spend(filter([]), [])
      assert level.scope == :org

      assert [%{unit: %{id: eng_id}, children: [%{unit: %{id: platform_id}}]}] = level.units
      assert eng_id == c.engineering.id
      assert platform_id == c.platform.id

      assert Enum.map(level.principals, & &1.principal.id) == [c.shared_principal.id]
      assert level.unattributed.totals.requests == 2
      assert level.total.requests == 7

      [eng] = level.units
      assert eng.totals.requests + 1 + level.unattributed.totals.requests == level.total.requests
      assert Decimal.equal?(level.total.cost_usd, Decimal.new("0.70"))
      assert eng.active == 3
    end

    test "a unit level is its children plus its direct members", %{corpus: c} do
      level = Org.spend(filter([{:org_unit, :eq, c.engineering.id}]), [])
      assert {:unit, %{id: id}} = level.scope
      assert id == c.engineering.id
      assert level.unattributed == nil

      assert [platform] = level.units
      assert platform.totals.requests == 3
      assert platform.active == 2
      assert Enum.map(level.principals, & &1.principal.id) == [c.bob.id]
      assert level.total.requests == 4
      assert platform.totals.requests + 1 == level.total.requests
    end

    test "a person level is that person's rows", %{corpus: c} do
      level = Org.spend(filter([{:principal, :eq, c.ann.id}]), [])
      assert {:principal, %{id: id}} = level.scope
      assert id == c.ann.id
      assert level.total.requests == 2
      assert Decimal.equal?(level.total.cost_usd, Decimal.new("0.20"))

      unattributed = Org.spend(filter([{:principal, :eq, Org.unattributed_value()}]), [])
      assert unattributed.scope == :unattributed
      assert unattributed.total.requests == 2

      missing = Org.spend(filter([{:org_unit, :eq, Ecto.UUID.generate()}]), [])
      assert {:missing, :unit, _id} = missing.scope
      assert missing.total.requests == 0
    end
  end

  describe "activity/2" do
    test "a person's buckets partition their spend, and attributed + unattributed == all",
         %{corpus: c} do
      ann = Org.activity(filter([{:principal, :eq, c.ann.id}]))

      assert Enum.map(ann, &{&1.activity, &1.requests}) |> Enum.sort() ==
               [{"explore", 1}, {"implement", 1}]

      all = Org.activity(filter([]))
      attributed = Org.activity(filter([{:principal, :exists, true}]))
      unattributed = Org.activity(filter([{:principal, :exists, false}]))

      by = fn rows -> Map.new(rows, &{&1.activity, &1.requests}) end
      assert Enum.sum(Enum.map(all, & &1.requests)) == 7

      assert by.(all) ==
               Map.merge(by.(attributed), by.(unattributed), fn _k, a, b -> a + b end)

      # The residuals are rows, not gaps: the bot's unlabeled turn and the
      # three requests that served no turn.
      labels = Insights.residual_labels()
      assert by.(all)[labels.unplaced] == 4
    end
  end

  describe "products/2" do
    test "paging recent outputs leaves aggregate totals and person scope intact", %{corpus: c} do
      person = filter([{:principal, :eq, c.ann.id}])
      first = Org.products(person, limit: 1)
      next = Org.products(person, limit: 1, offset: 1)
      assert length(first.recent) == 1
      assert next.recent == []
      assert next.output_count == first.output_count
      assert next.outputs == first.outputs
      assert next.work_products == first.work_products
    end

    test "outputs and work products reach a person through the producing turn", %{corpus: c} do
      ann = Org.products(filter([{:principal, :eq, c.ann.id}]))
      assert ann.outputs == [%{kind: "commit", count: 1}]
      assert ann.repositories == [%{repository: "github.com/example/app", count: 1}]
      assert ann.work_products == [%{kind: "code_change", source: "confirmed", count: 1}]
      assert ann.producing_turns == 1
      assert Decimal.equal?(ann.turn_cost_usd, Decimal.new("0.10"))
      assert [%{kind: "commit", session_id: session_id}] = ann.recent
      assert session_id == c.sessions.s1.id

      bob = Org.products(filter([{:principal, :eq, c.bob.id}]))
      assert bob.output_count == 0
      assert bob.repositories == []
      assert bob.producing_turns == 0
      assert bob.turn_cost_usd == nil

      platform = Org.products(filter([{:org_unit, :eq, c.platform.id}]))
      assert platform.output_count == 1
    end
  end

  describe "waste/2 and sessions/2" do
    test "the priced partition narrows to the person", %{corpus: c} do
      ann = Org.waste(filter([{:principal, :eq, c.ann.id}]))
      assert ann.requests == 2
      assert Decimal.equal?(ann.replay_overpay_usd, Decimal.new("0.04"))

      bob = Org.waste(filter([{:principal, :eq, c.bob.id}]))
      assert bob.requests == 1
      assert bob.replay_overpay_usd == nil
    end

    test "paging sessions preserves the selected person and archetype summary", %{corpus: c} do
      person = filter([{:principal, :eq, c.bob.id}])
      first = Org.sessions(person, limit: 1)
      next = Org.sessions(person, limit: 1, offset: 1)
      assert length(first.recent) == 1
      assert next.recent == []
      assert next.archetypes == first.archetypes
    end

    test "archetypes conserve per scope and the recent list carries the purpose", %{corpus: c} do
      bob = Org.sessions(filter([{:principal, :eq, c.bob.id}]))

      assert [%{archetype: "build_out", sessions: 1, outcomes: %{"shipped" => 1}}] =
               bob.archetypes

      assert [%{purpose: "Ship the checkout page"}] = bob.recent

      # A label from outside the scope never lands as a $0 row.
      ann = Org.sessions(filter([{:principal, :eq, c.ann.id}]))
      assert Enum.map(ann.archetypes, & &1.archetype) == [unsummarized_label()]

      eng = Org.sessions(filter([{:org_unit, :eq, c.engineering.id}]))

      assert Map.new(eng.archetypes, &{&1.archetype, &1.sessions}) ==
               %{"build_out" => 1, unsummarized_label() => 2}
    end
  end

  describe "adoption/2 and coverage/2" do
    test "adoption counts the roster and is stated only once every unit is marked complete",
         %{corpus: c} do
      platform = Org.adoption(filter([{:org_unit, :eq, c.platform.id}]))
      assert %{units: 1, members: 2, active: 2, roster_complete?: false} = platform

      assert Enum.map(platform.first_seen, & &1.principal.id) |> Enum.sort() ==
               Enum.sort([c.ann.id, c.bot_principal.id])

      {:ok, _} = Org.update_unit(c.platform.id, %{roster_complete: true})
      assert Org.adoption(filter([{:org_unit, :eq, c.platform.id}])).roster_complete?

      # The org is complete only when every unit is.
      org = Org.adoption(filter([]))
      assert %{units: 2, members: 3, active: 3, roster_complete?: false} = org
      {:ok, _} = Org.update_unit(c.engineering.id, %{roster_complete: true})
      assert Org.adoption(filter([])).roster_complete?

      assert Org.adoption(filter([{:principal, :eq, c.ann.id}])) == nil
    end

    test "coverage denominators narrow with the scope", %{corpus: c} do
      org = Org.coverage(filter([]))
      assert %{sessions: 4, turns: 4, labeled_turns: 3, summarized_sessions: 1} = org

      ann = Org.coverage(filter([{:principal, :eq, c.ann.id}]))
      assert %{sessions: 1, turns: 2, labeled_turns: 2, summarized_sessions: 0} = ann
    end

    # Labels once read "6065.5%" for one agent's month: every ephemeral
    # anchor in range was added, unscoped, to that agent's stored labeled
    # turns, and an anchor pinned to a stored turn counted twice.
    test "labeled turns stay a subset of the scope's own turns", %{corpus: c} do
      [r2] = requests_of(c.sessions.s1, c.turns.t2)
      [r6] = requests_of(c.sessions.s4)

      # Pinned (ADR-0278): r2 served Ann's stored, already-labeled turn t2.
      anchor!(r2, "finished")
      # No stored turn: the orphan key's request is known only by its label.
      anchor!(r6, "closed")
      # Provisional snapshots of a turn still calling tools are not turns.
      anchor!(r6, "observed")

      assert %{turns: 5, labeled_turns: 4} = Org.coverage(filter([]))
      assert %{turns: 2, labeled_turns: 2} = Org.coverage(filter([{:principal, :eq, c.ann.id}]))
      assert %{turns: 1, labeled_turns: 1} = Org.coverage(filter([{:principal, :eq, c.bob.id}]))
    end
  end

  defp requests_of(session),
    do: Repo.all(from r in RequestRecord, where: r.derived_session_id == ^session.id)

  defp requests_of(session, turn) do
    Repo.all(
      from r in RequestRecord,
        where: r.derived_session_id == ^session.id and r.serving_turn_id == ^turn.id
    )
  end

  defp anchor!(request, boundary) do
    insight =
      Repo.insert!(%TurnInsight{
        digest_hash: :crypto.hash(:sha256, "#{request.id}-#{boundary}"),
        summary: "an ephemeral label",
        activity: "explore",
        domain: "backend",
        model_id: "wf-labeler",
        backend_id: "stub",
        taxonomy_version: "v1"
      })

    Repo.insert!(%LabeledRequest{
      gateway_request_id: request.id,
      turn_insight_id: insight.id,
      boundary: boundary
    })
  end
end
