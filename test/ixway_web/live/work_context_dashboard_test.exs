defmodule IxwayWeb.WorkContextDashboardTest do
  use IxwayWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  alias Ixway.Observe.Extract.{LabeledTurn, Labeler, WorkContext}
  alias Ixway.Observe.{Message, RequestRecord}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Query.Filter.Ecto, as: FilterEcto
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    Ixway.TreeCorpus.seed_and_derive(store_content: true)
    turn = Repo.one!(from m in Message, where: m.turn_boundary, order_by: m.inserted_at, limit: 1)

    context =
      WorkContext.normalize(%{
        "contexts" => [
          %{
            "name" => "dashboard-project",
            "repository" => "github.com/team/dashboard",
            "workspace" => "~/dashboard",
            "source" => "observed"
          }
        ]
      })

    {:ok, insight} =
      Labeler.label_turn(Ixway.ExtractStubBackend, %{
        digest: WorkContext.render(context) <> "dashboard fixture"
      })

    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: turn.id, turn_insight_id: insight.id})
    )

    Repo.update_all(RequestRecord,
      set: [serving_turn_id: turn.id, requested_at: DateTime.utc_now()]
    )

    %{
      session_id:
        Repo.one!(
          from a in Ixway.Observe.Agent, where: a.id == ^turn.agent_id, select: a.session_id
        )
    }
  end

  test "all usage dashboards honor the shared selector", %{conn: conn} do
    for path <- [
          "/organization",
          "/spend",
          "/cache",
          "/routing",
          "/agents/composition",
          "/waste",
          "/savings",
          "/inference-debt",
          "/workforce",
          "/insights",
          "/sessions",
          "/turns",
          "/outputs",
          "/requests"
        ] do
      {:ok, view, _html} = live(conn, path <> "?work_repository=github.com%2Fteam%2Fdashboard")
      html = render_async(view, 10_000)

      assert has_element?(view, ~s(select[name="work_repository[]"]))

      for field <- ~w(work_project work_workspace) do
        refute has_element?(view, ~s(select[name="#{field}"])), "#{path} exposes #{field}"
      end

      assert has_element?(
               view,
               ~s(select[name="work_repository[]"] option[selected][value="github.com/team/dashboard"])
             )

      refute html =~ "not_on_this_page"
      refute html =~ "outside your permitted disclosure"
      stop_dashboard(view)
    end
  end

  # Each live/2 call opens a separate test transport; unlike browser live
  # navigation, it does not reuse the sticky drawer. Finish both views and
  # await their termination before the next page shares this SQL owner.
  defp stop_dashboard(view) do
    children = live_children(view)
    monitored = for child <- [view | children], do: {child.pid, Process.monitor(child.pid)}
    Enum.each(children, &render_async(&1, 10_000))
    render_async(view, 10_000)
    GenServer.stop(view.pid)

    for {pid, ref} <- monitored do
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 10_000
    end
  end

  test "unknown clears correctly and context carries into sidebar and tabs", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/spend?work_repository=github.com%2Fteam%2Fdashboard")

    assert has_element?(
             view,
             ~s(a[href="/sessions?work_repository=github.com%2Fteam%2Fdashboard"])
           )

    assert has_element?(view, "#spend-work-context", "github.com/team/dashboard")

    refute has_element?(view, "#spend-work-context-group-form")

    view
    |> form("#spend-filters", %{"work_repository" => ["__ixway_unknown_context__"]})
    |> render_change()

    assert has_element?(
             view,
             ~s(select[name="work_repository[]"] option[selected][value="__ixway_unknown_context__"])
           )

    assert render(view) =~ "Work repository: Unknown"
    view |> form("#spend-filters", %{"work_repository" => [""]}) |> render_change()
    assert_patch(view, "/spend")
  end

  test "a multi-select can include labeled requests and the Unknown bucket together", %{
    conn: conn
  } do
    # The shared corpus labels every request. Give one request no serving turn.
    [first | _] = Repo.all(from r in RequestRecord, order_by: r.id, select: r.id)
    Repo.update_all(from(r in RequestRecord, where: r.id == ^first), set: [serving_turn_id: nil])

    {:ok, view, _} = live(conn, ~p"/requests")
    unknown = "__ixway_unknown_context__"
    repo = "github.com/team/dashboard"
    form(view, "#request-filters", %{"work_repository" => [repo, unknown]}) |> render_change()

    assert has_element?(
             view,
             "select[name='work_repository[]'] option[selected][value='#{unknown}']"
           )

    assert has_element?(
             view,
             "select[name='work_repository[]'] option[selected][value='#{repo}']"
           )

    filter =
      IxwayWeb.Filters.parse(%{"work_repository" => [unknown, repo]}, [:work_repository],
        entity: :requests
      )

    query = from(r in RequestRecord, as: :request)

    count = fn filter ->
      query
      |> FilterEcto.apply(filter, Bindings.get(:requests))
      |> Repo.aggregate(:count)
    end

    all = count.(Filter.new(:requests))

    only_known =
      count.(Filter.put(Filter.new(:requests), {:work_repository, :eq, repo}))

    assert only_known > 0 and only_known < all
    assert count.(filter) == all
  end

  test "session rows expose turn context without a session summary", %{conn: conn} do
    assert Repo.aggregate(Ixway.Observe.Extract.SessionInsight, :count) == 0
    {:ok, view, _html} = live(conn, "/sessions?work_repository=github.com%2Fteam%2Fdashboard")
    assert has_element?(view, "#sessions-table [aria-label='Work projects']", "dashboard-project")
  end

  test "session repository choices follow the window and keep a linked selection visible", %{
    conn: conn
  } do
    Repo.update_all(RequestRecord,
      set: [requested_at: DateTime.add(DateTime.utc_now(), -30, :day)]
    )

    {:ok, view, _html} = live(conn, "/sessions")

    refute has_element?(
             view,
             ~s(select[name="work_repository[]"] option[value="github.com/team/dashboard"])
           )

    {:ok, view, _html} = live(conn, "/sessions?window=all")

    assert has_element?(
             view,
             ~s(select[name="work_repository[]"] option[value="github.com/team/dashboard"])
           )

    {:ok, view, _html} = live(conn, "/sessions?work_repository=github.com%2Fteam%2Fdashboard")

    assert has_element?(
             view,
             ~s(select[name="work_repository[]"] option[selected][value="github.com/team/dashboard"])
           )

    assert has_element?(view, "#sessions-no-match")
  end

  test "directory-only project badges disclose the missing repository and match Unknown", %{
    conn: conn,
    session_id: session_id
  } do
    context =
      WorkContext.normalize(%{
        "contexts" => [
          %{
            "name" => "sample-app",
            "workspace" => "~/projects/sample-app",
            "source" => "observed"
          }
        ]
      })

    Repo.update_all(Ixway.Observe.Extract.TurnInsight, set: [work_context: context])

    {:ok, view, _html} = live(conn, "/sessions?work_repository=__ixway_unknown_context__")

    assert has_element?(view, "#session-#{session_id} [aria-label='Work projects']", "sample-app")

    assert has_element?(
             view,
             ~s(#session-#{session_id} [title*="Repository unknown"]),
             "repo unknown"
           )

    {:ok, view, _html} = live(conn, "/sessions?work_repository=github.com%2Fteam%2Fsample-app")
    refute has_element?(view, "#session-#{session_id}")
  end

  test "session rows omit a directory-only badge when a turn identifies that workspace's repo", %{
    conn: conn,
    session_id: session_id
  } do
    turn_id =
      Repo.one!(
        from m in Message,
          join: a in Ixway.Observe.Agent,
          on: a.id == m.agent_id,
          left_join: l in LabeledTurn,
          on: l.turn_id == m.id,
          where: a.session_id == ^session_id and m.turn_boundary and is_nil(l.turn_id),
          limit: 1,
          select: m.id
      )

    directory = WorkContext.from_body(%{"system" => "Working directory: /home/test/dashboard"})

    {:ok, insight} =
      Labeler.label_turn(Ixway.ExtractStubBackend, %{
        digest: WorkContext.render(directory) <> "directory-only fixture"
      })

    Repo.insert!(
      LabeledTurn.changeset(%LabeledTurn{}, %{turn_id: turn_id, turn_insight_id: insight.id})
    )

    {:ok, view, _html} = live(conn, "/sessions")
    badges = "#session-#{session_id} [aria-label='Work projects']"
    assert has_element?(view, badges <> ~s( [title^="github.com/team/dashboard"]))
    refute has_element?(view, badges, "repo unknown")
  end

  test "session detail omits all work context selectors", %{conn: conn, session_id: session_id} do
    {:ok, view, _html} = live(conn, "/sessions/#{session_id}")
    render_async(view, 10_000)

    for field <- ~w(work_project work_repository work_workspace) do
      refute has_element?(view, ~s(select[name="#{field}"]))
    end
  end
end
