defmodule IxwayWeb.InsightsLiveTest do
  @moduledoc """
  The insights page: the work-product ledger, category/keyword mix,
  recurrence report, and commonality clusters, rendered for a seeded corpus
  session.

  Async false like every dashboard page (global Observe state), plus the
  extraction backend config, the suite's one global.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.ExtractStubBackend
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallSelection,
    Eligibility,
    Insights,
    TurnInsight,
    Worker
  }

  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.TreeCorpus
  alias Ixway.TreeSnapshot

  setup_all do
    %{content_snapshot: TreeSnapshot.build(store_content: true)}
  end

  setup :register_and_log_in_user

  # `render_async/1` defaults to 100ms. This page's read is deliberately one
  # pass over the whole labeled plane — spend by purpose, the archetype
  # rollup, coverage, the ledger — so 100ms was never an assertion about
  # anything, and it turned a loaded machine into a red suite. The assertion
  # that matters is that the mount does not wait for it, which the
  # "mount paints" test makes directly.
  @async_timeout 5_000

  setup do
    original = Application.get_env(:ixway, Extract)
    Application.put_env(:ixway, Extract, backend: ExtractStubBackend)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Extract, original),
        else: Application.delete_env(:ixway, Extract)
    end)

    :ok
  end

  # The corpus plus a byte-identical twin of its first turn: nine turns over
  # eight labels, since the 2.1.332 recording has no such pair of its own.
  defp seed_and_label(snapshot) do
    session_id = TreeSnapshot.restore(snapshot)
    TreeCorpus.add_twin_turn()

    for turn_id <- Eligibility.eligible_turn_ids(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"turn_id" => turn_id})
            })

    for call <- CallSelection.selected_calls(),
        do:
          :ok =
            Worker.perform(%Oban.Job{
              args: Extract.automatic_args(%{"tool_call_id" => call.id})
            })

    session_id
  end

  # The purpose report opens on its Money measure; the turns' activity-by-domain
  # table is behind the Turns measure.
  defp show_turns(view) do
    view |> element("#purpose-measure-turns") |> render_click()
    view
  end

  # The page reads the whole labeled plane, which on a real one is seconds of
  # work; doing it in `mount` held the LiveView join open long enough that the
  # client gave up and showed the reconnect banner. The read is now a
  # `start_async` task, so the join returns on an empty page and the panels
  # arrive after. Asserting the mount is *empty* is the part that would have
  # failed before — `render_async/1` in the other tests only waits.
  test "empty insight panels keep their body insets", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/insights?window=all")
    render_async(view, @async_timeout)
    show_turns(view)

    assert has_element?(view, "#keywords-empty.px-4.py-6")

    assert has_element?(view, "#category-mix-empty")
  end

  test "mount paints before the read finishes", %{content_snapshot: snapshot, conn: conn} do
    seed_and_label(snapshot)

    # The first paint is the HTML render, which never starts the read, so it
    # is the loading state however fast the plane answers. Asserting the
    # connected view before `render_async` instead raced the task — and lost
    # more often once every page also mounts the Ask drawer (ADR-0141).
    first_paint =
      conn |> get(~p"/insights?window=all") |> html_response(200) |> LazyHTML.from_document()

    assert first_paint |> LazyHTML.query("#insights-loading") |> Enum.count() == 1
    assert first_paint |> LazyHTML.query("#category-mix") |> Enum.count() == 0

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")
    render_async(view, @async_timeout)

    refute has_element?(view, "#insights-loading")
    assert has_element?(show_turns(view), "#category-mix")
  end

  test "renders the purpose report, mix and archetypes for a labeled corpus", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    seed_and_label(snapshot)

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")
    html = render_async(view, @async_timeout)
    refute html =~ ~r/\bstages?[- ]\d/i

    # What used to be listed here is summarised with a way to where it went.
    assert has_element?(view, ~s|a#insights-products[href^="/outputs"]|, "Outputs")
    refute has_element?(view, "#insights-moved-products")

    assert has_element?(
             view,
             ~s|#insights-moved-repetition-link[href^="/inference-debt?method=repeats"]|
           )

    # None of the three moved panels is rendered here any more.
    refute has_element?(view, "#product-recent")
    refute has_element?(view, "#insight-clusters")
    refute has_element?(view, "#recurrence-report")

    # Sessions compared to sessions — with unsummarized ones counted rather
    # than dropped, and outcomes as counts rather than a rate.
    assert has_element?(view, "#archetypes")
    assert has_element?(view, "#archetypes-row-#{Insights.unsummarized_label()}")
    assert has_element?(view, "#archetypes")

    # Spend attributed to purpose, and the two residuals named rather than
    # hidden — the bars must add to the invoice.
    assert has_element?(view, "#purpose-spend-viz")
    assert has_element?(view, "#purpose-spend-viz", "Fix")
    assert has_element?(view, "#purpose-coverage")

    # Sessions counts conversations, not session rows.
    assert has_element?(view, "#insights-coverage", "1 sessions")
    # The turn count lives in the scope line, once.
    refute has_element?(view, "#insights-coverage", "turns")
    # Session-summary coverage, which is also the only place a labeling run's
    # progress is visible.
    assert has_element?(view, "#insights-session-coverage", "0 of 1 sessions summarized")
    assert has_element?(view, "#insights-session-coverage", "1 pending")

    # The category mix and keywords, from the stub's one label.
    show_turns(view)
    assert has_element?(view, "#purpose-coverage", "turns labeled")
    assert has_element?(view, "#category-mix")
    # Nine anchored turns over eight labels — the byte-identical twin pair
    # shares one label and both turns count (ADR-0033).
    assert has_element?(view, ".masu-row:has(#category-mix-row-fix-software)", "9")
    # Ranked bars, bounded — not a badge cloud. Keywords overlap (a turn
    # carries up to five), so the panel says so rather than implying a whole.
    assert has_element?(view, "#keyword-mix")
    assert has_element?(view, "#keyword-mix", "flaky-test")
    assert has_element?(view, "#keyword-mix", "login")
  end

  test "the default window is a week, and an explicit window still reads the whole plane", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    seed_and_label(snapshot)

    # The corpus is dated 2026-08-03: a week-wide default has none of it.
    {:ok, view, _html} = live(conn, ~p"/insights")
    render_async(view, @async_timeout)
    show_turns(view)
    assert has_element?(view, "#category-mix-empty")
    refute has_element?(view, "#category-mix-row-fix-software")

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")
    render_async(view, @async_timeout)
    show_turns(view)
    assert has_element?(view, "#category-mix-row-fix-software")
  end

  test "each panel shows its own skeleton until its own data lands", %{
    content_snapshot: snapshot,
    conn: conn
  } do
    seed_and_label(snapshot)

    skeletons =
      ~w(archetypes-loading money-loading mix-loading)

    first_paint = conn |> get(~p"/insights?window=all") |> html_response(200)
    document = LazyHTML.from_document(first_paint)

    for id <- skeletons, do: assert(document |> LazyHTML.query("##{id}") |> Enum.count() == 1)

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")
    render_async(view, @async_timeout)

    for id <- skeletons, do: refute(has_element?(view, "##{id}"))
  end

  test "extraction off is said out loud, never an empty lie", %{conn: conn} do
    Application.delete_env(:ixway, Extract)

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")

    assert has_element?(view, "#insights-extraction-off", "Labeling is off")

    # The step is the setting, not an environment variable and a mix task.
    assert has_element?(
             view,
             ~s(a#insights-extraction-off-step[href="/configure/intelligence?tab=labeling#setting-extract-backend"])
           )

    refute has_element?(view, "#insights-extraction-off", "IXWAY_")
    refute has_element?(view, "#insights-extraction-off", "mix ")
  end

  test "a labeled plane does not show the off banner", %{content_snapshot: snapshot, conn: conn} do
    seed_and_label(snapshot)

    {:ok, view, _html} = live(conn, ~p"/insights?window=all")

    refute has_element?(view, "#insights-extraction-off")
  end

  # ADR-0064 §8: the aggregate tables resolve to sets of turns or
  # sessions, and `/turns` and `/sessions` list them.
  # Each drill: the anchor names its target; following it lands with the
  # filter as chips; a row the filter excludes is absent.
  test "work spend filters retain backend, class and asserted-user membership", %{conn: conn} do
    Ixway.WorkforceCorpus.seed()

    {:ok, view, _} =
      live(
        conn,
        ~p"/insights?window=all&activity=implement&backend=alpha&class=main&user=acct-ann"
      )

    render_async(view, @async_timeout)
    assert has_element?(view, "#filter-chip-backend-alpha")
    assert has_element?(view, "#filter-chip-class-main")
    assert has_element?(view, "#filter-chip-user-acct-ann")
    assert has_element?(view, ".masu-row:has(#purpose-spend-table-row-implement)", "$0.10")

    assert [%{"requests" => requests}] =
             view
             |> IxwayWeb.GridHelpers.page_rows("purpose-spend-table")
             |> Enum.filter(&(&1["activity"] =~ ~r/implement/i))

    assert String.trim(requests) == "1"
    refute has_element?(view, "#purpose-spend-table-row-explore")
    refute has_element?(view, ~s(#purpose-spend-viz a[href*="activity=implement"]))
    refute has_element?(view, "#category-mix-row-implement-backend a")
    refute has_element?(view, "a#insights-products[href]")
    refute has_element?(view, "#insights-moved-repetition-link[href]")

    for {backend, class, user} <- [
          {"missing-backend", "main", "acct-ann"},
          {"alpha", "subagent", "acct-ann"},
          {"alpha", "main", "unknown-account"}
        ] do
      {:ok, other, _} =
        live(
          conn,
          ~p"/insights?#{[window: "all", activity: "implement", backend: backend, class: class, user: user]}"
        )

      render_async(other, @async_timeout)
      refute has_element?(other, "#purpose-spend-table-row-implement")
    end
  end

  describe "drills" do
    setup %{content_snapshot: snapshot, conn: _conn} do
      session_id = seed_and_label(snapshot)

      # One turn relabeled, so every drill has a row to exclude.
      [first | _rest] = Insights.turns(Filter.new(:turns))

      Repo.update_all(
        from(ti in TurnInsight, where: ti.id == type(^first.turn_insight_id, Ecto.UUID)),
        set: [activity: "implement", keywords: ["nowhere"], summary: "wrote the release notes"]
      )

      [other | _rest] = Insights.turns(Filter.put(Filter.new(:turns), {:activity, :eq, "fix"}))

      %{session_id: session_id, implement: first, fix: other}
    end

    defp follow(view, selector, conn) do
      {:error, {:live_redirect, %{to: to}}} = view |> element(selector) |> render_click()
      {:ok, target, _html} = live(conn, to)
      {to, target}
    end

    # ADR-0064 P3-A: the page's scope is its URL, one chip narrows
    # every panel, the coverage line says so, and the drills carry it.
    test "a URL filter narrows every panel, states the scope, and rides along on the drills",
         %{conn: conn, implement: implement, fix: fix} do
      {:ok, view, _html} = live(conn, ~p"/insights?activity=implement&window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#filter-chip-activity-implement", "Turn activity: Implement")
      assert has_element?(view, "#insights-scope", "narrowed to the filter")
      show_turns(view)

      # The turn-grain panels admit the relabeled turn and nothing else.
      assert has_element?(view, ".masu-row:has(#category-mix-row-implement-software)", "1")
      refute has_element?(view, "#category-mix-row-fix-software")
      assert has_element?(view, "#keyword-mix", "nowhere")
      refute has_element?(view, "#keyword-mix", "login")
      assert has_element?(view, "#insights-labeled", "1")

      # A drill keeps the page's scope; the row's own leaf replaces it on
      # the same field rather than stacking.
      href = "/turns?activity=implement&domain=software&via=insights&window=all"
      assert has_element?(view, ~s(#category-mix-row-implement-software a[href="#{href}"]))

      {_to, target} = follow(view, "#category-mix-row-implement-software a", conn)
      assert has_element?(target, ".masu-row:has(#turns-table-row-#{implement.turn_id})")
      refute has_element?(target, ".masu-row:has(#turns-table-row-#{fix.turn_id})")
    end

    test "the chip's cross returns the page to the whole plane", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/insights?activity=implement&window=all")
      render_async(view, @async_timeout)
      show_turns(view)
      refute has_element?(view, "#category-mix-row-fix-software")

      view |> element("#filter-chip-activity-implement-remove") |> render_click()
      assert_patch(view, "/insights?window=all")
      render_async(view, @async_timeout)

      refute has_element?(view, "#insights-scope")
      assert has_element?(view, "#category-mix-row-fix-software")
      assert has_element?(view, "#category-mix-row-implement-software")
    end

    test "a change from the bar patches the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      view
      |> element("#insights-filters")
      |> render_change(%{"keyword" => "nowhere", "_target" => ["keyword"]})

      assert_patch(view, "/insights?keyword=nowhere&window=all")
      render_async(view, @async_timeout)
      show_turns(view)
      assert has_element?(view, "#category-mix-row-implement-software")
      refute has_element?(view, "#category-mix-row-fix-software")
    end

    test "a dimension this page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/insights?status=ok&window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, "#filter-ignored-status", "ignored status=ok")
      refute has_element?(view, "#insights-scope")
      show_turns(view)
      assert has_element?(view, "#category-mix-row-fix-software")
    end

    test "a window narrows the plane by when its turns were opened", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/insights?window=hour")
      render_async(view, @async_timeout)

      # The corpus is dated 2026-08-03: nothing opened in the last hour.
      assert has_element?(view, "#insights-scope")
      show_turns(view)
      assert has_element?(view, "#category-mix-empty")
      assert has_element?(view, "#insights-labeled", "0")
    end

    test "the category mix opens the turns of one activity and domain", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      show_turns(view)
      href = "/turns?activity=fix&domain=software&via=insights&window=all"

      assert has_element?(
               view,
               ~s(#category-mix-row-fix-software a[data-row-link][href="#{href}"])
             )

      {to, target} = follow(view, "#category-mix-row-fix-software a", conn)
      assert to == href
      assert has_element?(target, "#filter-chip-activity-fix", "Activity: Fix")
      assert has_element?(target, "#filter-chip-domain-software", "Domain: Software")
      assert has_element?(target, "#scope-via", "Purpose")
      assert has_element?(target, ".masu-row:has(#turns-table-row-#{fix.turn_id})")
      refute has_element?(target, ".masu-row:has(#turns-table-row-#{implement.turn_id})")
    end

    test "a purpose bar opens the turns of its activity; a residual stays put", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      # A part with no priced amount draws no arc, so there is nothing to open.
      Repo.update_all("gateway_requests", set: [cost_usd: Decimal.new("0.25"), unpriced: false])
      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      href = "/turns?activity=fix&via=insights&window=all"
      assert has_element?(view, ~s(#purpose-spend-viz svg a[href="#{href}"]))

      refute has_element?(
               view,
               ~s(#purpose-spend-viz a[href*="activity=#{Insights.residual_labels().overhead}"])
             )

      {_to, target} = follow(view, ~s(#purpose-spend-viz svg a[href="#{href}"]), conn)
      assert has_element?(target, ".masu-row:has(#turns-table-row-#{fix.turn_id})")
      refute has_element?(target, ".masu-row:has(#turns-table-row-#{implement.turn_id})")
    end

    test "the labeled-turns and money tiles open the turns and spend behind them", %{
      conn: conn
    } do
      Repo.update_all("gateway_requests", set: [cost_usd: Decimal.new("0.25"), unpriced: false])
      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      assert has_element?(view, ~s(a#insights-labeled[href="/turns?via=insights&window=all"]))
      assert has_element?(view, ~s(a#insights-spend[href="/spend?via=insights&window=all"]))
      assert has_element?(view, "#insights-spend", "All")
    end

    # Spend cannot narrow requests by the session that served them, so its
    # total would be another population's.
    test "the money tile stays put under a scope Spend cannot read", %{conn: conn} do
      Repo.update_all("gateway_requests", set: [cost_usd: Decimal.new("0.25"), unpriced: false])
      {:ok, view, _html} = live(conn, ~p"/insights?window=all&activity=fix")
      render_async(view, @async_timeout)

      refute has_element?(view, "a#insights-spend")
      assert has_element?(view, "div#insights-spend")
    end

    # The tile reads the page's window; its hint said "All time" under any.
    test "the spend tile's hint names the window the figure covers", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/insights?window=week")
      render_async(view, @async_timeout)

      assert has_element?(view, "#insights-spend", "7d")
      refute has_element?(view, "#insights-spend", "all time")
    end

    test "a keyword bar opens the turns tagged with it", %{
      conn: conn,
      implement: implement,
      fix: fix
    } do
      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      href = "/turns?keyword=login&via=insights&window=all"
      assert has_element?(view, ~s(#keyword-mix svg a[href="#{href}"]))

      {_to, target} = follow(view, ~s(#keyword-mix svg a[href="#{href}"]), conn)
      assert has_element?(target, "#filter-chip-keyword-login", "Keyword: login")
      assert has_element?(target, ".masu-row:has(#turns-table-row-#{fix.turn_id})")
      refute has_element?(target, ".masu-row:has(#turns-table-row-#{implement.turn_id})")
    end

    test "an archetype opens its sessions, and an outcome pill narrows them", %{
      conn: conn,
      session_id: session_id
    } do
      Application.put_env(:ixway, Extract, backend: ExtractStubBackend, session_tier: true)

      :ok =
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"session_id" => session_id})
        })

      {:ok, view, _html} = live(conn, ~p"/insights?window=all")
      render_async(view, @async_timeout)

      href = "/sessions?archetype=focused_task&via=insights&window=all"
      assert has_element?(view, ~s(#archetypes-row-focused_task a[data-row-link][href="#{href}"]))

      assert has_element?(
               view,
               ~s(#archetype-focused_task-delivered[href="/sessions?archetype=focused_task&outcome=delivered&via=insights&window=all"])
             )

      # The unsummarized row names no archetype: no link, an inert cell.
      refute has_element?(view, "#archetypes-row-#{Insights.unsummarized_label()} a")

      {to, target} = follow(view, "#archetypes-row-focused_task a", conn)
      assert to == href

      assert has_element?(
               target,
               "#filter-chip-archetype-focused_task",
               "Archetype: Focused task"
             )

      assert has_element?(target, "#sessions-table tr#session-#{session_id}")

      {:ok, other, _html} = live(conn, ~p"/sessions?archetype=exploration&window=all")
      refute has_element?(other, "#sessions-table tr#session-#{session_id}")
    end
  end
end
