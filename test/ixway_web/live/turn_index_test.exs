defmodule IxwayWeb.TurnIndexTest do
  @moduledoc """
  `/turns`: one row per labeled turn, filtered from its URL, and the
  landing the aggregate tables drill to (ADR-0067 R7).

  Async false: labeling resolves its backend from application config, and
  the page reads global Observe state.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Eligibility, Insights, TurnInsight, Worker}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeSnapshot

  alias IxwayWeb.{Drill, Filters, GridHelpers}

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  describe "the turns page" do
    setup :register_and_log_in_user

    setup %{content_snapshot: snapshot} do
      original = Application.get_env(:ixway, Extract)
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Extract, original),
          else: Application.delete_env(:ixway, Extract)
      end)

      session_id = TreeSnapshot.restore(snapshot)

      for turn_id <- Eligibility.eligible_turn_ids(),
          do:
            :ok =
              Worker.perform(%Oban.Job{
                args: Extract.automatic_args(%{"turn_id" => turn_id})
              })

      # The corpus is pinned to a fixed date and the page reads a week; one
      # constant shift moves the ledger to two hours ago without reordering it.
      delta = DateTime.diff(DateTime.utc_now(), ~U[2026-08-03 20:00:00.000000Z], :second) - 7200

      Repo.update_all(
        from(r in "gateway_requests",
          update: [
            set: [requested_at: fragment("? + make_interval(secs => ?)", r.requested_at, ^delta)]
          ]
        ),
        []
      )

      [first, second | _rest] = Insights.turns(Filter.new(:turns))

      # One turn relabeled, so a filter has something to exclude.
      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
        set: [activity: "implement", keywords: ["nowhere"]]
      )

      %{session_id: session_id, implement: first, fix: second}
    end

    test "the heading carries scope and Ask, and the Session column sorts", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/turns")

      assert has_element?(view, "p.page-scope", "7d")
      assert has_element?(view, "[data-page-ask-context]")

      assert has_element?(
               view,
               "#turns-table [role=columnheader][data-key=started_at][aria-sort=descending]"
             )

      Masu.Test.sort(view, GridHelpers.grid_id(view, "turns-table"), {"session", :asc})

      assert grid_sorts(view, "turns-table") == [%{"key" => "session", "dir" => "asc"}]
      sessions = view |> GridHelpers.page_rows("turns-table") |> Enum.map(& &1["session"])
      assert sessions == Enum.sort(sessions)
    end

    test "lists the labeled turns of the window, narrowed from the URL", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/turns")

      assert has_element?(view, "#turns-coverage", "turns, labeled or not")
      # The labeled count is the scope line's alone.
      refute has_element?(view, "#turns-coverage", "labeled of")
      assert has_element?(view, "#turns-table-row-#{implement.turn_id}")
      assert has_element?(view, "#turns-table-row-#{fix.turn_id}")
      assert has_element?(view, "#turns-table-row-#{fix.turn_id}", "fixed the flaky login test")
      assert has_element?(view, "#turn-#{fix.turn_id}-tokens")

      {:ok, view, _html} = live(conn, ~p"/turns?activity=fix")

      assert has_element?(view, "#filter-chip-activity-fix", "Activity: Fix")
      assert has_element?(view, "#turns-table-row-#{fix.turn_id}")
      refute has_element?(view, "#turns-table-row-#{implement.turn_id}")

      {:ok, view, _html} = live(conn, ~p"/turns?keyword=nowhere")
      assert has_element?(view, "#turns-table-row-#{implement.turn_id}")
      refute has_element?(view, "#turns-table-row-#{fix.turn_id}")

      # Nothing in the last hour: an empty state, not the whole plane.
      {:ok, view, _html} = live(conn, ~p"/turns?window=hour")
      refute has_element?(view, "#turns-table")
      assert has_element?(view, "#turns-coverage", "0 turns, labeled or not")
    end

    test "a turn whose requests are all unpriced reads UNPRICED, not a dash with a count", %{
      conn: conn,
      implement: turn
    } do
      assert is_nil(turn.cost_usd)
      assert turn.unpriced > 0

      {:ok, view, _html} = live(conn, ~p"/turns")

      assert has_element?(view, "#turn-#{turn.turn_id}-cost", "UNPRICED")
      refute view |> element("#turn-#{turn.turn_id}-cost") |> render() =~ "—"
    end

    test "a chip's ✕ patches the dimension away", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/turns?activity=implement")
      refute has_element?(view, "#turns-table-row-#{fix.turn_id}")

      view |> element("#filter-chip-activity-implement-remove") |> render_click()
      assert_patched(view, ~p"/turns")

      assert has_element?(view, "#turns-table-row-#{fix.turn_id}")
      assert has_element?(view, "#turns-table-row-#{implement.turn_id}")
      refute has_element?(view, "#filter-chip-activity-implement")
    end

    # R5: a dimension this page cannot apply is visible, never silently dropped.
    test "a dimension the page cannot apply renders as an ignored chip", %{
      conn: conn,
      implement: implement
    } do
      {:ok, view, _html} = live(conn, ~p"/turns?archetype=focused_task&bogus=1")

      assert has_element?(view, "#filter-ignored-archetype")
      assert has_element?(view, "#filter-ignored-bogus")
      assert has_element?(view, "#turns-table-row-#{implement.turn_id}")
    end

    test "a badge narrows this page in place", %{conn: conn, implement: implement, fix: fix} do
      {:ok, view, _html} = live(conn, ~p"/turns")

      view |> element("#turn-#{fix.turn_id}-activity") |> render_click()
      assert_patched(view, ~p"/turns?activity=fix")

      assert has_element?(view, "#filter-chip-activity-fix")
      refute has_element?(view, "#turns-table-row-#{implement.turn_id}")
    end

    test "a row opens the turn on its session's timeline, highlighted", %{
      conn: conn,
      session_id: session_id,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/turns?activity=fix")

      href = Drill.to({:session, session_id, turn: fix.turn_id}, %{via: :turns})
      row = ".masu-row:has(#turns-table-row-#{fix.turn_id})"
      assert has_element?(view, ~s(#turns-table-row-#{fix.turn_id} a[href="#{href}"]))

      # The whole row is the click target: one marked link, no row handler.
      refute has_element?(view, "#{row}[phx-click]")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#{row} a[data-row-link]")
             |> Enum.map(&(LazyHTML.attribute(&1, "href") |> List.first())) == [href]

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#turns-table-row-#{fix.turn_id} a[data-row-link]") |> render_click()

      assert to == href

      # Activating the row anywhere follows the same link.
      {:ok, view, _html} = live(conn, ~p"/turns?activity=fix")
      grid = GridHelpers.grid_id(view, "turns-table")
      assert Masu.Test.activate_row(view, grid, fix.turn_id) == {:navigate, href}

      {:ok, target, _html} = live(conn, to)
      assert has_element?(target, ~s(#turn-insight-#{fix.turn_id}[aria-current="true"]))
    end
  end

  describe "the turns page without a labeling backend" do
    setup :register_and_log_in_user

    setup do
      original = Application.get_env(:ixway, Extract)
      Application.delete_env(:ixway, Extract)

      # Restore both ways: a test below configures a backend, and leaving it
      # set when there was none before hands every later test a labeling tier
      # it never asked for.
      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Extract, original),
          else: Application.delete_env(:ixway, Extract)
      end)

      :ok
    end

    # The fresh install: no traffic, no backend. The page used to say "No
    # turns match this filter" — true, and no help — or that the tier runs
    # "when an extraction backend is configured", without saying where.
    test "says labeling is off, links the setting, and names no command", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/turns")

      assert has_element?(view, "#turns-labeling-off", "Labeling is off")

      assert has_element?(
               view,
               ~s(a#turns-labeling-off-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
             )

      assert has_element?(view, "#turns-empty", "labeling is off")

      text = view |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
      refute text =~ "`"
      refute text =~ "mix ixway"
      refute text =~ "IXWAY_"
    end

    test "unlabeled turns under a configured backend point at the backfill", %{
      conn: conn,
      content_snapshot: snapshot
    } do
      Application.put_env(:ixway, Extract, backend: Ixway.ExtractStubBackend)
      TreeSnapshot.restore(snapshot)

      {:ok, view, _html} = live(conn, ~p"/turns?window=all")

      refute has_element?(view, "#turns-labeling-off")
      assert has_element?(view, "#turns-empty", "none labeled yet")

      assert has_element?(
               view,
               ~s(a#turns-labeling-pending-step[href="/configure/instance?tab=operations#operation-card-extract"])
             )
    end
  end

  test "turns is a nav id, so a drill can name it as its origin" do
    assert %{path: "/turns", label: "Turns"} = Filters.nav_entry(:turns)

    assert Drill.to({:turns, Filter.put(Filter.new(:turns), {:activity, :eq, "fix"})}, %{
             via: :insights,
             window: :month
           }) == "/turns?activity=fix&via=insights&window=month"
  end

  # The grid's applied sort, as its wire config states it. Its header cells
  # are rendered once and then drawn by the browser.
  defp grid_sorts(view, table) do
    [wire] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{table} [data-masu]")
      |> LazyHTML.attribute("data-masu")

    Jason.decode!(wire)["query"]["sorts"]
  end
end
