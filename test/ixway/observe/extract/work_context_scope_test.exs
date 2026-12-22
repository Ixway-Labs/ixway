defmodule Ixway.Observe.Extract.WorkContextScopeTest do
  # Seeds TreeCorpus, whose content-addressed rows collide with the other
  # corpus modules' inserts; one group keeps them from deadlocking.
  use Ixway.DataCase, async: true, group: :corpus
  alias Ixway.Observe.Extract.{LabeledSession, LabeledTurn, Labeler, WorkContext}
  alias Ixway.Observe.Extract.WorkContext.Scope
  alias Ixway.Observe.{Message, RequestRecord, Sessions}
  alias Ixway.Query.{Bindings, Filter}

  setup do
    session_id = Ixway.TreeCorpus.seed_and_derive(store_content: true)
    turn = Repo.one!(from m in Message, where: m.turn_boundary, order_by: m.inserted_at, limit: 1)

    context =
      WorkContext.normalize(%{
        "contexts" => [
          %{
            "name" => "beta",
            "source" => "observed",
            "repository" => "github.com/team/beta",
            "workspace" => "~/beta"
          },
          %{
            "name" => "alpha",
            "source" => "reported",
            "repository" => "github.com/team/alpha",
            "workspace" => "~/alpha"
          }
        ]
      })

    {:ok, insight} =
      Labeler.label_turn(Ixway.ExtractStubBackend, %{
        digest: WorkContext.render(context) <> "context filter fixture"
      })

    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: turn.id, turn_insight_id: insight.id})
    )

    ids = Repo.all(from r in RequestRecord, order_by: r.inserted_at, select: r.id)

    Repo.update_all(RequestRecord,
      set: [serving_turn_id: nil, cost_usd: Decimal.new("1"), unpriced: false]
    )

    known = Enum.take(ids, 2)

    Repo.update_all(from(r in RequestRecord, where: r.id in ^known),
      set: [serving_turn_id: turn.id]
    )

    %{known: known, total: length(ids), session_id: session_id, context: context, turn: turn}
  end

  test "every request dashboard matches the full combination without multiplying sends", %{
    known: known,
    total: total
  } do
    for dashboard <- [
          :requests,
          :sessions,
          :composition,
          :waste,
          :savings,
          :debt,
          :routing,
          :insights,
          :overview,
          :spend,
          :insight_requests
        ] do
      bindings = Bindings.get(dashboard)
      query = from r in RequestRecord, as: :request, select: r.id
      filter = Filter.new(bindings.entity) |> Filter.put({:work_project, :eq, "alpha, beta"})

      assert MapSet.new(query |> Filter.Ecto.apply(filter, bindings) |> Repo.all()) ==
               MapSet.new(known)

      unknown = Filter.new(bindings.entity) |> Filter.put({:work_project, :exists, false})
      assert length(query |> Filter.Ecto.apply(unknown, bindings) |> Repo.all()) == total - 2
      excluded = Filter.new(bindings.entity) |> Filter.put({:work_project, :neq, "alpha, beta"})
      assert length(query |> Filter.Ecto.apply(excluded, bindings) |> Repo.all()) == total - 2
    end
  end

  test "a key-scoped option list reads only those keys' served turns", %{known: known} do
    since = DateTime.add(DateTime.utc_now(), -365, :day)

    keys =
      Repo.all(
        from r in RequestRecord, where: r.id in ^known, distinct: true, select: r.virtual_key_id
      )

    assert keys != [] and Enum.all?(keys, & &1)
    assert Scope.options(:work_repository, keys, since) == Scope.options(:work_repository)
    assert Scope.options(:work_repository, [Ecto.UUID.generate()], since) == []
    assert Scope.options(:work_repository, keys, DateTime.utc_now()) == []
  end

  test "repository and workspace scopes share the published query values", %{known: known} do
    query = from r in RequestRecord, as: :request, select: r.id

    for {field, value} <- [
          work_repository: "github.com/team/alpha, github.com/team/beta",
          work_workspace: "~/alpha, ~/beta"
        ] do
      filter = Filter.new(:requests) |> Filter.put({field, :in, [value]})

      assert MapSet.new(query |> Filter.Ecto.apply(filter, Bindings.get(:requests)) |> Repo.all()) ==
               MapSet.new(known)

      assert value in Scope.options(field)
    end

    filter = Filter.new(:requests) |> Filter.put({:work_repository, :contains, "team/alpha"})
    assert length(query |> Filter.Ecto.apply(filter, Bindings.get(:requests)) |> Repo.all()) == 2
    refute "alpha" in Scope.options(:work_project)
    assert "alpha, beta" in Scope.options(:work_project)
  end

  test "session choices come from served requests in the window and custody, not summary labels",
       %{
         known: [request_id | _],
         session_id: session_id
       } do
    filter = %{
      Filter.new(:sessions)
      | time_range: %{window: :week, from: nil, to: nil}
    }

    Repo.update_all(RequestRecord,
      set: [requested_at: DateTime.add(DateTime.utc_now(), -30, :day)]
    )

    # Requests predate the current window, even though anchored
    # labels still exist and the old global picker would offer them.
    assert Scope.session_options(:work_repository, filter) == []

    {:ok, summary} =
      Labeler.label_session(Ixway.ExtractStubBackend, %{
        digest:
          WorkContext.render(%{
            "contexts" => [
              %{"name" => "summary-only", "repository" => "github.com/team/summary-only"}
            ]
          }) <> "session choice fixture",
        counts: %{hard_products: 0, turns_seen: 1, turns_total: 1}
      })

    Repo.insert!(
      LabeledSession.changeset(%LabeledSession{}, %{
        session_id: session_id,
        session_insight_id: summary.id
      })
    )

    request_at = DateTime.utc_now()

    Repo.update_all(from(r in RequestRecord, where: r.id == ^request_id),
      set: [requested_at: request_at]
    )

    expected = ["github.com/team/alpha, github.com/team/beta"]
    assert Scope.session_options(:work_repository, filter) == expected

    # The selected repository must not hide alternative choices. Other
    # clauses, including Personal's forced key custody, still constrain them.
    selected = Filter.put(filter, {:work_repository, :eq, "github.com/team/elsewhere"})
    assert Scope.session_options(:work_repository, selected) == expected
    empty_custody = Filter.put(filter, {:key_id, :in, []})
    assert Scope.session_options(:work_repository, empty_custody) == []

    bounded = %{
      filter
      | time_range: %{
          window: nil,
          from: DateTime.add(request_at, -3600),
          to: DateTime.add(request_at, -1)
        }
    }

    assert Scope.session_options(:work_repository, bounded) == []
  end

  test "turn scopes and session badges work before session extraction", %{
    turn: turn,
    context: context,
    session_id: session_id
  } do
    filter = Filter.new(:turns) |> Filter.put({:work_project, :eq, "alpha, beta"})
    query = from lt in LabeledTurn, as: :labeled_turn, select: lt.turn_id
    assert [turn.id] == query |> Filter.Ecto.apply(filter, Bindings.get(:turns)) |> Repo.all()
    filter = Filter.new(:sessions) |> Filter.put({:work_project, :eq, "alpha, beta"})

    assert [%{id: ^session_id, requests: 2, work_context: ^context}] =
             Sessions.overview(
               filter: %{filter | time_range: %{window: :all, from: nil, to: nil}}
             )
  end

  test "breakdowns conserve request counts and priced spend, including unknown", %{total: total} do
    rows = Scope.breakdown(Filter.new(:requests), :work_project)
    assert Enum.sum_by(rows, & &1.requests) == total

    assert Decimal.equal?(
             Enum.reduce(rows, Decimal.new(0), &Decimal.add(&1.cost_usd, &2)),
             Decimal.new(total)
           )

    assert %{requests: 2} = Enum.find(rows, &(&1.value == "alpha, beta"))
    assert %{requests: count} = Enum.find(rows, &is_nil(&1.value))
    assert count == total - 2

    [known] =
      Scope.breakdown(
        Filter.new(:requests) |> Filter.put({:work_project, :eq, "alpha, beta"}),
        :work_project
      )

    assert known.requests == 2
  end
end
