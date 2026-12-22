defmodule IxwayWeb.ExploreLiveTest do
  @moduledoc """
  `/explore`: the builder round-trips to a spec, a run renders its shape
  by element id, problems land beside the builder with their paths, the
  JSON form is runnable as-is, and saved queries come back.

  The query repo reads committed rows, so a run here sees only what the
  migrations committed — the seeded `Default` project — which is enough to
  prove a result renders; the answers themselves are
  `Ixway.Query.QuestionsTest`'s.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.AccountsFixtures
  alias Ixway.Execution.Project
  alias Ixway.SavedQueries

  setup :register_and_log_in_user

  test "sharing names an explicit project audience and private definitions stay hidden", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/explore")
    assert has_element?(view, "#explore-save-audience option[value=private]", "Only me")
    view |> element("#explore-save") |> render_submit(%{"name" => "Private question"})
    [private] = Ixway.SavedQueries.list(user)
    refute private.shared

    view
    |> element("#explore-save")
    |> render_submit(%{
      "name" => "Shared question",
      "audience" => Project.default_id()
    })

    shared = Ixway.SavedQueries.list(user) |> Enum.find(&(&1.name == "Shared question"))
    assert shared.shared
    assert shared.project_id == Project.default_id()
    other = AccountsFixtures.user_fixture()
    assert Ixway.SavedQueries.get(other, private.id) == nil
    assert Ixway.SavedQueries.get(other, shared.id).id == shared.id
  end

  test "mounts with the requests builder, the filter bar and the nav entry", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/explore")

    assert has_element?(view, "#explore-builder")
    assert has_element?(view, "#explore-entity option[selected][value=requests]")
    assert has_element?(view, "#explore-filters")
    assert has_element?(view, "#explore-filter-window-week[checked]")
    assert has_element?(view, "#explore-run")
    assert has_element?(view, "#explore-spec")
    refute has_element?(view, "#explore-result")
    assert html =~ ~p"/explore"
  end

  test "group-by dimensions render as a checklist, not a field of toggle chips", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/explore")

    refute has_element?(view, "#explore-group-dims option")
    refute has_element?(view, "#explore-group-dims .badge")

    document = LazyHTML.from_fragment(html)
    rows = LazyHTML.query(document, "#explore-group-dims label")
    checkboxes = LazyHTML.query(rows, ~s(input[type="checkbox"].checkbox))

    # More than one groupable dimension on the default `requests` entity,
    # each its own row wrapping a visible checkbox, or a click has nothing
    # to toggle.
    assert Enum.count(rows) > 1
    assert Enum.count(checkboxes) == Enum.count(rows)

    view
    |> form("#explore-builder", %{"entity" => "requests", "group_dims" => ["model"]})
    |> render_change()

    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=model][checked]")
    assert has_element?(view, "#explore-by-model.ix-chip")
  end

  test "the order join gives each select room instead of clipping the first", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    assert has_element?(view, ~s(#explore-order[class*="min-w-[8rem]"]))
    assert has_element?(view, ~s(#explore-order-dir[class*="min-w-[8rem]"]))
  end

  test "running an ungrouped count over projects renders a stat and the spec JSON", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view
    |> form("#explore-builder", %{"entity" => "projects"})
    |> render_change()

    view
    |> form("#explore-builder", %{
      "entity" => "projects",
      "shape" => "stat",
      "agg" => %{"0" => %{"agg" => "count", "measure" => ""}}
    })
    |> render_change()

    html = view |> element("#explore-run") |> render_click()

    assert has_element?(view, "#explore-result")
    # The shared tile, named by the reader-facing measure.
    assert has_element?(view, "#explore-chart .ix-stat .ix-stat-value", "1")
    assert has_element?(view, "#explore-chart .ix-stat .ix-label", "Projects")
    assert has_element?(view, "#explore-result h2", "Projects")
    assert has_element?(view, "#explore-table-row-0")
    assert html =~ "result "
    assert has_element?(view, "#explore-spec", ~s("from": "projects"))
    assert has_element?(view, "#explore-sql")
    refute has_element?(view, "#explore-problems")
  end

  test "the result table sorts by its headers and the heading carries a scope line", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")
    assert has_element?(view, "h1", "Data Explorer")
    assert has_element?(view, "[data-page-ask-context]")

    html = view |> element("#explore-run") |> render_click()
    assert html =~ "result "
    assert has_element?(view, "#explore-table [role=columnheader][aria-sort]")
  end

  # Headers, the title and the pickers printed `sum_cost_usd`,
  # `model` and `tool_calls`. The spec and its JSON keep the schema names.
  test "a result, its title and the pickers read by reader-facing names", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/explore")
    assert html =~ "Tool calls"

    spec =
      Jason.encode!(%{
        "from" => "requests",
        "group_by" => ["model"],
        "aggregate" => [%{"sum" => "cost_usd"}, %{"p95" => "ttft_ms"}],
        "time_range" => %{"window" => "week"},
        "shape" => "table"
      })

    view |> form("#explore-spec-form", %{"spec" => spec}) |> render_submit()

    assert has_element?(view, "#explore-result h2", "Spend and TTFT p95 by model")
    assert has_element?(view, "#explore-spec", ~s("sum": "cost_usd"))

    # The seeded Default project is the one committed row a run here sees.
    projects =
      Jason.encode!(%{
        "from" => "projects",
        "group_by" => ["status"],
        "aggregate" => [%{"count" => true}],
        "shape" => "table"
      })

    view |> form("#explore-spec-form", %{"spec" => projects}) |> render_submit()

    headers =
      view
      |> element("#explore-table")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[role=columnheader]")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert headers == ["Status", "Projects"]
    assert has_element?(view, "#explore-spec", ~s("count": true))

    view
    |> form("#explore-builder", %{"entity" => "turns"})
    |> render_change()

    # A turn's measures describe the request that opened it, not what the
    # Turns list shows, so they say so.
    assert render(view) =~ "Opening request cost"
  end

  test "a spec that does not parse shows each problem with its path", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    bad =
      Jason.encode!(%{
        "from" => "requests",
        "group_by" => ["nope"],
        "aggregate" => [%{"p99" => "cost_usd"}]
      })

    view |> form("#explore-spec-form", %{"spec" => bad}) |> render_submit()

    assert has_element?(view, "#explore-problems code", "group_by[0]")
    assert has_element?(view, "#explore-problems code", "aggregate[0]")
    refute has_element?(view, "#explore-result")

    view |> form("#explore-spec-form", %{"spec" => "not json"}) |> render_submit()
    assert has_element?(view, "#explore-problems", "not a JSON object")
  end

  test "running the JSON form syncs the builder to the spec", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    spec =
      Jason.encode!(%{
        "from" => "keys",
        "group_by" => ["status"],
        "aggregate" => [%{"count" => true}],
        "shape" => "bar"
      })

    view |> form("#explore-spec-form", %{"spec" => spec}) |> render_submit()

    assert has_element?(view, "#explore-entity option[selected][value=keys]")
    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=status][checked]")
    assert has_element?(view, "#explore-shape option[selected][value=bar]")
    assert has_element?(view, "#explore-result")
  end

  test "a pie and a histogram render their charts from the JSON form", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    # The seeded Default project is the one committed row a run here sees.
    pie =
      Jason.encode!(%{
        "from" => "projects",
        "group_by" => ["status"],
        "aggregate" => [%{"count" => true}],
        "shape" => "pie"
      })

    view |> form("#explore-spec-form", %{"spec" => pie}) |> render_submit()
    assert has_element?(view, "#explore-chart circle[data-slice]")
    # Named for the question it answers, not for its shape.
    assert has_element?(
             view,
             ~s(#explore-chart svg[aria-label="Projects by status"])
           )

    assert has_element?(view, "#explore-shape option[selected][value=pie]")

    histogram =
      Jason.encode!(%{
        "from" => "prices",
        "aggregate" => [%{"avg" => "usd_per_million"}],
        "shape" => "histogram",
        "bins" => 3
      })

    view |> form("#explore-spec-form", %{"spec" => histogram}) |> render_submit()
    # No price rows are committed here: a histogram of nothing has no
    # rows, but the builder shows the bins input for the shape.
    refute has_element?(view, "#explore-problems")
    assert has_element?(view, "#explore-bins[value='3']")
    assert has_element?(view, "#explore-result")
  end

  test "changing the entity resets the builder", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view
    |> form("#explore-builder", %{"entity" => "requests", "group_dims" => ["model"]})
    |> render_change()

    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=model][checked]")

    view |> form("#explore-builder", %{"entity" => "spend"}) |> render_change()
    assert has_element?(view, "#explore-entity option[selected][value=spend]")
    refute has_element?(view, "#explore-group-dims input[checked]")
  end

  test "a query can be saved, listed, loaded and deleted", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> form("#explore-builder", %{"entity" => "projects"}) |> render_change()
    view |> form("#explore-save", %{"name" => "ixq-projects-count"}) |> render_submit()

    assert [saved] = SavedQueries.list(user.id)
    assert saved.name == "ixq-projects-count"
    assert saved.spec["from"] == "projects"
    assert has_element?(view, "#saved-#{saved.id}", "ixq-projects-count")

    view |> form("#explore-builder", %{"entity" => "requests"}) |> render_change()
    view |> element("#saved-#{saved.id} button", "ixq-projects-count") |> render_click()
    assert has_element?(view, "#explore-entity option[selected][value=projects]")
    assert has_element?(view, "#explore-result")

    view |> element("#saved-#{saved.id} button[aria-label^='delete']") |> render_click()
    refute has_element?(view, "#saved-#{saved.id}")
    assert SavedQueries.list(user.id) == []
  end

  test "?spec= opens the page on a spec, runs it, and the builder reflects it", %{conn: conn} do
    spec =
      Jason.encode!(%{
        "from" => "projects",
        "group_by" => ["status"],
        "aggregate" => [%{"count" => true}],
        "shape" => "bar"
      })

    {:ok, view, _html} = live(conn, ~p"/explore?spec=#{spec}")

    assert has_element?(view, "#explore-result")
    assert has_element?(view, "#explore-entity option[selected][value=projects]")
    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=status][checked]")
    assert has_element?(view, "#explore-shape option[selected][value=bar]")

    {:ok, view, _html} = live(conn, ~p"/explore?spec=not-json")
    assert has_element?(view, "#explore-problems", "not a JSON object")
  end

  test "a result offers a CSV export under the same spec, with prose only on purpose", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view
    |> form("#explore-spec-form", %{"spec" => Jason.encode!(%{"from" => "projects"})})
    |> render_submit()

    assert has_element?(view, "#explore-export[href*='/explore/export.csv?spec=']")
    refute has_element?(view, "#explore-export-prose")

    view
    |> form("#explore-spec-form", %{
      "spec" => Jason.encode!(%{"from" => "sessions", "time_range" => %{"last" => "7d"}})
    })
    |> render_submit()

    assert has_element?(view, "#explore-export-prose[href*='prose=true']")
  end

  test "a saved query can be pinned to the overview and unpinned", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> form("#explore-builder", %{"entity" => "projects"}) |> render_change()
    view |> form("#explore-save", %{"name" => "ixq-pin-me"}) |> render_submit()
    [saved] = SavedQueries.list(user.id)
    refute saved.pinned

    view |> element("#saved-#{saved.id} button[aria-label^='pin ']") |> render_click()
    assert [%{pinned: true}] = SavedQueries.list(user.id)
    assert has_element?(view, "#saved-#{saved.id} button[aria-label^='unpin ']")

    view |> element("#saved-#{saved.id} button[aria-label^='unpin ']") |> render_click()
    assert [%{pinned: false}] = SavedQueries.list(user.id)
  end

  test "the page opens on questions to start from, and one of them runs", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    assert has_element?(view, "#explore-library")
    assert has_element?(view, "#explore-starter-spend-by-model")
    assert has_element?(view, "#explore-recents")

    # The library is open while there is nothing to read, and gets out of
    # the way once there is.
    assert has_element?(view, "#explore-library-toggle[aria-expanded=true]")

    view |> element("#explore-starter-who-models") |> render_click()

    assert has_element?(view, "#explore-result")
    assert has_element?(view, "#explore-entity option[selected][value=requests]")
    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=model][checked]")
    assert has_element?(view, "#explore-library-toggle[aria-expanded=false]")
  end

  test "a measure brings its own description, and only the aggregations it declares", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/explore")

    # The written description is the option text, not a bare atom.
    assert html =~ "Cache read: input tokens served from the provider&#39;s cache"

    view
    |> form("#explore-builder", %{
      "entity" => "requests",
      "agg" => %{"0" => %{"measure" => "ttft_ms"}}
    })
    |> render_change()

    # `ttft_ms` declares avg/p50/p95/p99/max/min and no sum, so no sum is
    # offered — the planner would refuse it, and a control that can compose
    # a refusal is a control that lies.
    assert has_element?(view, ~s(select[name="agg[0][agg]"] option[value=p99]))
    refute has_element?(view, ~s(select[name="agg[0][agg]"] option[value=sum]))

    # And the aggregation that no longer applies is corrected rather than
    # carried into a spec the planner rejects.
    refute has_element?(view, "#explore-problems")
    assert has_element?(view, ~s(select[name="agg[0][agg]"] option[selected][value=avg]))
  end

  test "the shape switcher over the result re-runs the question", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    spec =
      Jason.encode!(%{
        "from" => "projects",
        "group_by" => ["status"],
        "aggregate" => [%{"count" => true}],
        "shape" => "table"
      })

    view |> form("#explore-spec-form", %{"spec" => spec}) |> render_submit()

    assert has_element?(view, "#explore-shape-table[aria-pressed=true]")
    refute has_element?(view, "#explore-chart")

    view |> element("#explore-shape-bar") |> render_click()

    assert has_element?(view, "#explore-shape-bar[aria-pressed=true]")
    assert has_element?(view, "#explore-shape option[selected][value=bar]")
    assert has_element?(view, "#explore-chart")
    assert has_element?(view, "#explore-result-meta", "bar")
  end

  test "a where-chip says what the question is narrowed to, and comes off", %{conn: conn} do
    spec =
      Jason.encode!(%{
        "from" => "projects",
        "where" => %{"status" => %{"eq" => "active"}},
        "aggregate" => [%{"count" => true}]
      })

    {:ok, view, _html} = live(conn, ~p"/explore?spec=#{spec}")

    assert has_element?(view, "#explore-filter-chips")
    assert has_element?(view, "#filter-chip-status-active")

    view |> element("#filter-chip-status-active button") |> render_click()

    refute has_element?(view, "#filter-chip-status-active")
    assert has_element?(view, "#explore-filters")
  end

  test "a by-chip comes off without opening the picker", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view
    |> form("#explore-builder", %{"entity" => "requests", "group_dims" => ["model"]})
    |> render_change()

    assert has_element?(view, "#explore-by-model")

    view |> element("#explore-by-model button") |> render_click()

    refute has_element?(view, "#explore-by-model")
    refute has_element?(view, "#explore-group-dims input[type=checkbox][value=model][checked]")
  end

  @tag :regression
  test "a picker stays open while it is being used", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    # The folded filter panel defers its choices until it is opened. Active
    # clauses are still part of the form when the panel is folded away.
    refute has_element?(view, "#explore-filter-panel select")
    assert has_element?(view, "#explore-filter-panel.hidden")
    assert has_element?(view, "#explore-dim-panel.hidden")
    assert has_element?(view, "#explore-add-dim[aria-expanded=false]")

    view |> element("#explore-add-dim") |> render_click()

    assert has_element?(view, "#explore-add-dim[aria-expanded=true]")
    refute has_element?(view, "#explore-dim-panel.hidden")

    # The regression this guards: the panel is full of controls that
    # re-render the page on every click, and it used to be held open by
    # `:focus-within`, so it shut on the first one.
    view
    |> form("#explore-builder", %{"entity" => "requests", "group_dims" => ["model"]})
    |> render_change()

    refute has_element?(view, "#explore-dim-panel.hidden")
    assert has_element?(view, "#explore-group-dims input[type=checkbox][value=model][checked]")

    # One panel at a time, and the button that opened it closes it.
    view |> element("#explore-filter-add") |> render_click()
    refute has_element?(view, "#explore-filter-panel.hidden")
    assert has_element?(view, "#explore-dim-panel.hidden")

    view |> element("#explore-filter-add") |> render_click()
    assert has_element?(view, "#explore-filter-panel.hidden")
  end

  test "the where panel survives setting one of its own controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-filter-add") |> render_click()
    refute has_element?(view, "#explore-filter-panel.hidden")

    # A `<select>` in this panel is what broke it: opening the native popup
    # took focus out of the panel, and the panel went with it.
    assert has_element?(view, "#explore-filter-panel select")

    view |> form("#explore-filters") |> render_change()

    refute has_element?(view, "#explore-filter-panel.hidden")
    assert has_element?(view, "#explore-filter-add[aria-expanded=true]")
  end

  test "a request can be split by a label that lives on its session", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-add-dim") |> render_click()

    # The planner traverses `:one` joins for a dotted field; the picker
    # used to walk the entity's own fields only, so a label on `sessions`
    # was a spec you could write and not a question you could build.
    assert has_element?(
             view,
             ~s{#explore-group-dims-joined input[type=checkbox][value="session.archetype"]}
           )

    # A `:many` join multiplies the rows an aggregate counts, so it is not
    # offered at all — `sessions` reaches `requests` that way.
    view |> form("#explore-builder", %{"entity" => "sessions"}) |> render_change()
    refute has_element?(view, ~s{#explore-group-dims-joined input[value^="requests."]})

    view |> form("#explore-builder", %{"entity" => "requests"}) |> render_change()

    view
    |> form("#explore-builder", %{"group_dims" => ["session.archetype"]})
    |> render_change()

    assert has_element?(view, "#explore-by-session-archetype")

    view |> element("#explore-run") |> render_click()

    refute has_element?(view, "#explore-problems")
    assert has_element?(view, "#explore-result")
  end

  test "the where panel reaches the columns the planner accepts, not the ones the bar draws", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-filter-add") |> render_click()

    # Not drawn until asked for — not merely hidden. These are the controls
    # that carry the big option lists, and half the page's bytes with them.
    refute has_element?(view, "#explore-filter-more-fields")
    view |> element("#explore-filter-more") |> render_click()
    assert has_element?(view, "#explore-filter-more-fields")

    # `dialect` declares `control: :none`, so the fixed bar never drew it
    # and this page could split by it while refusing to filter on it.
    assert has_element?(view, "#explore-filter-dialect")

    # A boolean gets three states, because "any" is one of them.
    assert has_element?(view, ~s{#explore-filter-stream option[value="false"]})

    # And the session's own columns are reachable from a request.
    assert has_element?(view, ~s{[id="explore-filter-session.archetype"]})
  end

  test "a filter on a joined field becomes a clause, a chip, and a query", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-filter-add") |> render_click()
    view |> element("#explore-filter-more") |> render_click()

    view
    |> form("#explore-filters", %{"session.archetype" => ["debug_loop"]})
    |> render_change()

    assert has_element?(view, "#filter-chip-session_archetype-debug_loop")

    view |> element("#explore-run") |> render_click()

    refute has_element?(view, "#explore-problems")
    assert has_element?(view, "#explore-result")
    assert has_element?(view, "#explore-spec", "session.archetype")

    # And it comes off the way every other chip does.
    view |> element("#filter-chip-session_archetype-debug_loop button") |> render_click()
    refute has_element?(view, "#filter-chip-session_archetype-debug_loop")
  end

  test "toggling Advanced leaves the where form usable", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-filter-add") |> render_click()
    refute has_element?(view, "#explore-filter-panel.hidden")

    # Advanced toggles two regions from one flag, one of them inside the
    # other form. Neither may take the filter form with it.
    view |> element("#explore-advanced") |> render_click()
    assert has_element?(view, "#explore-filters")
    refute has_element?(view, "#explore-filter-panel.hidden")

    view |> element("#explore-advanced") |> render_click()
    assert has_element?(view, "#explore-filters")
    assert has_element?(view, "#explore-filter-add")
    refute has_element?(view, "#explore-filter-panel.hidden")

    # And it still opens and closes afterwards.
    view |> element("#explore-filter-add") |> render_click()
    assert has_element?(view, "#explore-filter-panel.hidden")
    view |> element("#explore-filter-add") |> render_click()
    refute has_element?(view, "#explore-filter-panel.hidden")

    # A control in it still applies.
    view |> form("#explore-filters", %{"status" => ["ok"]}) |> render_change()
    assert has_element?(view, "#filter-chip-status-ok")
  end

  test "a filter set in the folded half survives being folded away", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    view |> element("#explore-filter-add") |> render_click()
    view |> element("#explore-filter-more") |> render_click()

    view |> form("#explore-filters", %{"dialect" => ["anthropic"]}) |> render_change()
    assert has_element?(view, "#filter-chip-dialect-anthropic")

    # Folded away the control is gone from the DOM, not merely hidden —
    # seventy-eight of them, several carrying the whole roster, is half the
    # page's bytes on a page most readers never open this on. So the clause
    # has to ride as one of the form's hidden inputs, or the next keystroke
    # reads the field as unset and silently takes the filter off.
    view |> element("#explore-filter-more") |> render_click()
    refute has_element?(view, "#explore-filter-dialect")
    assert has_element?(view, "#filter-chip-dialect-anthropic")

    view |> form("#explore-filters", %{"status" => ["ok"]}) |> render_change()

    assert has_element?(view, "#filter-chip-dialect-anthropic")
    assert has_element?(view, "#filter-chip-status-ok")

    # And it is still there to edit when the half comes back.
    view |> element("#explore-filter-more") |> render_click()
    assert has_element?(view, ~s{#explore-filter-dialect option[selected][value=anthropic]})
  end

  test "a panel control carries its name above it, not only its value", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")
    view |> element("#explore-filter-add") |> render_click()

    # Sixty-six controls all reading "any" say nothing about what any of
    # them asks. The label is the field's own, stacked over its control.
    assert has_element?(view, "#explore-filter-panel", "Backend")
    assert has_element?(view, "#explore-filter-panel", "Class")

    assert has_element?(
             view,
             ~s{#explore-filter-panel div[class*="flex-col"] > #explore-filter-key-picker select#explore-filter-key}
           )
  end

  test "the machinery stays behind Advanced until it is asked for", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")

    assert has_element?(view, "#explore-advanced[aria-expanded=false]")

    view |> element("#explore-advanced") |> render_click()

    assert has_element?(view, "#explore-advanced[aria-expanded=true]")
    assert has_element?(view, "#explore-spec")
    assert has_element?(view, "#explore-order")
    # "The API" is named: the route and the credential a scheduled pull needs.
    assert has_element?(view, "#explore-api-hint", "POST /api/admin/query")
    assert has_element?(view, "#explore-api-hint", "admin bearer token")
  end

  describe "the text box" do
    test "opens on the text of the question the builder holds, and follows the builder", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/explore")

      assert has_element?(view, ~s{#explore-text[value="requests since:7d | stats count()"]})

      view
      |> form("#explore-builder", %{"entity" => "requests", "group_dims" => ["model"]})
      |> render_change()

      assert has_element?(
               view,
               ~s{#explore-text[value="requests since:7d | stats count() by model"]}
             )

      view |> form("#explore-builder", %{"entity" => "projects"}) |> render_change()
      assert has_element?(view, ~s{#explore-text[value="projects | stats count()"]})
    end

    test "a question that parses rebuilds the builder from it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/explore")

      view
      |> form("#explore-text-form", %{"text" => "keys since:24h | stats count() by status"})
      |> render_change()

      assert has_element?(view, "#explore-entity option[selected][value=keys]")
      assert has_element?(view, "#explore-group-dims input[type=checkbox][value=status][checked]")
      refute has_element?(view, "#explore-text-problems")
    end

    test "a question that does not parse says where, and leaves the builder alone", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/explore")

      view
      |> form("#explore-text-form", %{"text" => "keys stauts:x | stats count()"})
      |> render_change()

      assert has_element?(view, "#explore-text-mark mark", "stauts:x")

      # The echo is the query character for character, so the mark lines up
      # with the text it names — no template whitespace before it.
      echo = view |> element("#explore-text-mark") |> render() |> LazyHTML.from_fragment()
      assert LazyHTML.text(echo) == "keys stauts:x | stats count()"
      assert has_element?(view, "#explore-text-problems", "did you mean status")
      assert has_element?(view, "#explore-text[aria-invalid=true]")
      assert has_element?(view, "#explore-entity option[selected][value=requests]")

      # Run runs what was edited last; a question that does not parse runs
      # nothing, rather than the builder's older one.
      view |> element("#explore-run") |> render_click()
      refute has_element?(view, "#explore-result")
    end

    test "Enter runs the typed question and keeps what the builder cannot hold", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/explore")
      text = "projects | stats count() as n by status | sort -n | shape bar"

      view |> form("#explore-text-form", %{"text" => text}) |> render_submit()

      assert has_element?(view, "#explore-result")
      assert has_element?(view, ~s(#explore-text[value="#{text}"]))
      # The alias and its sort survived: the builder has no `as`.
      assert has_element?(view, "#explore-spec", ~s("as": "n"))
      assert has_element?(view, "#explore-shape option[selected][value=bar]")

      # The Run button re-runs the typed question, alias and all.
      view |> element("#explore-run") |> render_click()
      refute has_element?(view, "#explore-problems")
      assert has_element?(view, "#explore-spec", ~s("as": "n"))
    end

    test "a problem the planner finds is pointed back into the text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/explore")

      text =
        "requests since:2026-01-01T00:00:00Z until:2026-06-01T00:00:00Z | stats count()"

      view |> form("#explore-text-form", %{"text" => text}) |> render_submit()

      refute has_element?(view, "#explore-result")
      assert has_element?(view, "#explore-text-mark mark", "since:2026-01-01T00:00:00Z")
      assert has_element?(view, "#explore-text-problems", "90")
    end

    test "a question run from elsewhere lands in the text box", %{conn: conn} do
      spec = Jason.encode!(%{"from" => "projects", "aggregate" => [%{"count" => true}]})
      {:ok, view, _html} = live(conn, ~p"/explore?spec=#{spec}")

      assert has_element?(view, ~s{#explore-text[value="projects | stats count()"]})
    end

    # The bar can post only the top-level leaves (`Filter.clauses/1`); an
    # `or`, or a `not` over a branch, is carried through its edits and
    # drawn as a chip of its own, never dropped (ADR-0064's R5).
    test "a condition the filter bar cannot draw survives a filter-bar edit", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/explore")

      view
      |> form("#explore-text-form", %{
        "text" => "requests (model:a or model:b) since:7d | stats count()"
      })
      |> render_change()

      assert has_element?(view, "#explore-filter-chips-node-0", "model:a or model:b")

      view |> element("#explore-filter-add") |> render_click()

      view
      |> form("#explore-filters", %{"window" => "day", "status" => ["ok"]})
      |> render_change()

      assert has_element?(
               view,
               ~s{#explore-text[value="requests status:(ok) and (model:a or model:b) since:24h | stats count()"]}
             )

      assert has_element?(view, "#explore-filter-chips-node-0", "model:a or model:b")
      assert has_element?(view, "#filter-chip-status-ok")
    end

    test "a carried condition comes off by its chip, and a leaf chip leaves it alone", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/explore")

      view
      |> form("#explore-text-form", %{
        "text" => "requests model:a not (model:a and stream:true) since:7d | stats count()"
      })
      |> render_change()

      # The leaf chip for `model:a` must not reach into the carried `not`.
      view |> element("#filter-chip-model-a button") |> render_click()

      assert has_element?(
               view,
               ~s{#explore-text[value="requests not (model:a and stream:true) since:7d | stats count()"]}
             )

      view |> element("#explore-filter-chips-node-0 button") |> render_click()

      refute has_element?(view, "#explore-filter-chips-node-0")
      assert has_element?(view, ~s{#explore-text[value="requests since:7d | stats count()"]})
    end

    test "?spec= with an or keeps it through a filter-bar edit", %{conn: conn} do
      spec =
        Jason.encode!(%{
          "from" => "requests",
          "time_range" => %{"last" => "7d"},
          "where" => %{"or" => [%{"model" => "a"}, %{"model" => "b"}]},
          "aggregate" => [%{"count" => true}]
        })

      {:ok, view, _html} = live(conn, ~p"/explore?spec=#{spec}")
      assert has_element?(view, "#explore-filter-chips-node-0", "model:a or model:b")

      view |> form("#explore-filters", %{"window" => "day"}) |> render_change()

      assert has_element?(
               view,
               ~s{#explore-text[value="requests (model:a or model:b) since:24h | stats count()"]}
             )

      view |> element("#explore-run") |> render_click()
      assert has_element?(view, "#explore-spec", ~s("or"))
    end

    test "suggestions follow the cursor and close on request", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/explore")
      box = element(view, "#explore-text-box")

      render_hook(box, "complete", %{"text" => "requests mod", "cursor" => 12})

      assert has_element?(
               view,
               ~s(#explore-completions li[data-value="model:"][data-from="9"][data-to="12"])
             )

      assert has_element?(view, "#explore-text[aria-expanded=true]")

      render_hook(box, "complete", %{"text" => "requests status:", "cursor" => 16})
      assert has_element?(view, ~s(#explore-completions li[data-value="upstream_error"]))

      render_hook(box, "complete_close", %{})
      refute has_element?(view, "#explore-completions")
      assert has_element?(view, "#explore-text[aria-expanded=false]")
    end
  end
end
