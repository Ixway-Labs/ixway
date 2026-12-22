defmodule IxwayWeb.SessionShowTest do
  @moduledoc """
  The flame graph view of a session, which once had no test of any kind.

  `/sessions/:id` was absent from the dashboard suite's page list, so nothing
  asserted it mounts, nothing asserted the conservation invariant it displays,
  and nothing asserted that provenance actually renders. The data layer's
  conservation test proves `Tree.build/1` conserves; it says nothing about
  whether the number a person reads off the screen is that number.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.DashboardMetrics, only: [delimit: 1]
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Billed, Ledger, RequestRecord, Session, Sessions}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.{Drill, FlameGraph, GridHelpers, Waterfall}

  setup_all do
    %{
      tree_snapshot: Ixway.TreeSnapshot.build(tree: true)
    }
  end

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  test "harness badge keeps origin evidence in its hover text", %{conn: conn} do
    session_id = seeded_session()

    for {name, source, label} <- [
          {"opencode", "client_reported", "OpenCode"},
          {"pi", "client_reported", "Pi"},
          {"lemieux", "client_reported", "Lemieux"},
          {"codex", "client_reported", "Codex"},
          {"claude_code", "client_reported", "Claude Code"},
          {"cursor", "client_reported", "Cursor"},
          {"codex", nil, "Codex"},
          {"claude_code", "inferred", "Claude Code"},
          {"lemieux", "inferred", "Lemieux"},
          {"roo_code", "inferred", "Roo Code"},
          {"oh_my_pi", "inferred", "oh-my-pi"},
          {"other", "unknown", "Unknown"},
          {nil, nil, "Unknown"}
        ] do
      Repo.update_all(from(s in Session, where: s.id == ^session_id),
        set: [harness: name, harness_source: source]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      assert has_element?(view, "#session-harness", "Harness: " <> label)

      badge =
        view
        |> element("#session-harness")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#session-harness")

      assert LazyHTML.text(badge) |> String.trim() == "Harness: " <> label
      [hint] = LazyHTML.attribute(badge, "title")

      cond do
        source == "client_reported" -> assert hint =~ "client-reported"
        name == "lemieux" -> assert hint =~ "Lemieux-Ixway/1"
        name == "roo_code" -> assert hint =~ "RooCode user agent"
        name == "oh_my_pi" -> assert hint =~ "omp user agent"
        name in ["codex", "claude_code"] -> assert hint =~ "Inferred"
        true -> assert hint =~ "could not be identified"
      end

      view |> element("#tab-timeline") |> render_click()
      assert has_element?(view, "#session-harness", "Harness: " <> label)
    end
  end

  test "the way back is the origin the reader drilled from", %{conn: conn} do
    session_id = seeded_session()

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
    assert has_element?(view, ~s(#scope-via[href="/sessions"]), "Sessions")

    {:ok, drilled, _html} = live(conn, ~p"/sessions/#{session_id}?via=insights")
    assert has_element?(drilled, ~s(#scope-via[href="/insights"]), "Purpose")
  end

  test "an unrelated update skips the populated session detail", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/sessions/#{seeded_session()}?view=timeline")
    assert has_element?(view, "#session-requests")
    assert_no_page_diff(view)
    assert_no_page_diff(view, refresh_pending: true, timeline_tick_armed?: true)
  end

  test "a sort for a column no header offers is ignored, not a crash", %{conn: conn} do
    session_id = seeded_session()
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

    table = "session-requests-table"
    grid = GridHelpers.grid_id(view, table)

    for field <- ["no_such_column_#{System.unique_integer([:positive])}", "__struct__"] do
      Masu.Test.sort(view, grid, {field, :desc})
      assert grid_sorts(view, table) == []
    end

    Masu.Test.sort(view, grid, {:duration_ms, :desc})
    assert grid_sorts(view, table) == [%{"key" => "duration_ms", "dir" => "desc"}]
  end

  # Replay remains a secondary diagnostic linked to the owning report.
  test "replay diagnostics open the waste page narrowed to this session", %{conn: conn} do
    session_id = seeded_session()
    session = Repo.get!(Session, session_id)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

    href =
      Drill.to(
        {:waste, Filter.put(Filter.new(:requests), {:session, :eq, session_id})},
        %{window: %{from: session.started_at, to: nil}, via: :sessions}
      )

    assert href =~ "session=#{session_id}"
    assert href =~ "from="
    assert has_element?(view, ~s(a#session-replay-diagnostics[href="#{href}"]))

    {:error, {:live_redirect, %{to: to}}} =
      view |> element("#session-replay-diagnostics") |> render_click()

    {:ok, waste, _html} = live(conn, to)
    assert has_element?(waste, "#filter-chip-session-#{session_id}", "Session")
    assert has_element?(waste, "#filter-chip-window", "Since 2026-08-02 12:00")
    refute has_element?(waste, "#filter-invalid")

    assert has_element?(
             waste,
             ~s(#scope-via[href="/sessions?from=#{URI.encode_www_form(DateTime.to_iso8601(session.started_at))}"]),
             "Sessions"
           )
  end

  test "the flame graph shows token reconciliation and provenance on its frames", %{conn: conn} do
    session_id = seeded_session()

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

    # The conservation invariant, as a person reads it off the page rather
    # than as the data layer computes it.
    assert has_element?(view, "#session-input", "Uncached input")
    assert has_element?(view, "#session-output", "Output tokens")
    assert has_element?(view, "#session-cache", "Prompt cache")
    assert has_element?(view, "#session-cache-read [title='Not reported']")
    assert has_element?(view, "#session-cache-share", "Cache-read share unavailable")
    assert render(view) =~ "Replay diagnostics"

    # And the tokens actually landed, rather than the page rendering an empty
    # shell that satisfies every string match above.
    refute has_element?(view, "#tree-empty")

    view |> element("#include-unplaced") |> render_click()
    frames = carriers(view)
    assert [_ | _] = frames

    for node <- frames do
      assert has_element?(view, "#{grid_row("largest-frames", node.id)} .badge", node.method),
             "#{node.kind} #{node.name} rendered without its provenance"
    end

    refute render(view) =~ "No provenance recorded",
           "a frame claimed a number with no provenance behind it"
  end

  test "the session summary separates uncached input and reports cache reads as a share of input",
       %{conn: conn} do
    session_id = seeded_session()

    Repo.update_all(from(r in RequestRecord, where: r.derived_session_id == ^session_id),
      set: [
        usage: %{
          "input_tokens" => 120,
          "cache_read_tokens" => 800,
          "cache_write_5m_tokens" => 80,
          "output_tokens" => 500
        }
      ]
    )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

    assert has_element?(view, "#session-input .ix-stat-value", "120")
    assert has_element?(view, "#session-output .ix-stat-value", "500")
    assert has_element?(view, "#session-cache-read", "800")
    assert has_element?(view, "#session-cache-write", "80")
    assert has_element?(view, "#session-cache-share", "80.0% cache read")
  end

  # The graph's own assertions run against the captured corpus rather than
  # `seeded_session/0`. That envelope produces a session root and a single
  # residual — two nodes, one level — against which every claim about depth,
  # ancestry and zooming passes without being tested. `TreeCorpus` is two
  # agents, several turns, and a compaction excluded from the thread.
  describe "the graph" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "labels every frame it draws, however narrow", %{conn: conn, session_id: session_id} do
      # The `<div>` renderer hid the label on anything under 4% of the width,
      # which on a real session is nearly every frame: the graph was rows of
      # blank rectangles. Each frame is now its own SVG viewport and clips its
      # own label, so there is no width at which a name is dropped.
      nodes = Sessions.subtree(session_id, "0000")

      {frames, _hidden} =
        nodes |> FlameGraph.layout() |> FlameGraph.focus(FlameGraph.full_window())

      # Guards the guard: this corpus has to be deep and wide enough that a
      # label could plausibly have been dropped for narrowness.
      assert length(frames) > 20
      assert Enum.max_by(nodes, & &1.depth).depth >= 4

      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      for frame <- frames do
        assert has_element?(view, ~s(.flame-frame > rect[phx-value-key="#{frame.key}"] ~ text)),
               "#{frame.kind} #{frame.key} drew no label"
      end
    end

    test "hands the hover readout the attributes it reads", %{conn: conn, session_id: session_id} do
      # The readout is JS, so nothing here proves it renders. What it does
      # prove is the half that broke: `data-tip-1`..`data-tip-4` were written
      # here and read as `dataset.tip1` there, which is always undefined — the
      # dataset getter only uppercases a dash followed by a *letter*. Every
      # line came back empty and the tooltip hid itself on both tabs.
      #
      # `assets/js/flame_tip.js` now looks these up by the same literal
      # strings, so asserting the strings exist is a real coupling test.
      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      for attribute <- ~w(data-tip-headline data-tip-sub data-tip-detail data-tip-note) do
        assert has_element?(view, ".flame-frame[#{attribute}]"),
               "no frame carries #{attribute} — the hover readout renders that line empty"
      end

      assert has_element?(view, ~s(#flame-graph > [data-flame-tip][popover="manual"])),
             "the readout must be a direct child of the element the hook measures"

      # The visual tooltip is custom. Screen readers still get a per-frame label.
      refute has_element?(view, ".flame-graph title"),
             "a frame carries an svg:title — the browser will draw its own tooltip too"

      # And the sentence it carried is still on the frame for a screen reader.
      assert has_element?(view, ".flame-frame > rect[role=button][aria-label*='tokens']")
    end

    test "says how many frames were too small to draw", %{conn: conn, session_id: session_id} do
      # Whatever the graph omits, it omits out loud — a flame graph that
      # silently drops frames reads as a complete account of the session.
      {_frames, hidden} =
        session_id
        |> Sessions.subtree("0000")
        |> FlameGraph.layout()
        |> FlameGraph.focus(FlameGraph.full_window())

      assert hidden > 0, "corpus no longer exercises the drop — pick a wider session"

      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#frames-hidden", "#{hidden}")
    end

    test "the range selector narrows the graph without re-rooting it",
         %{conn: conn, session_id: session_id} do
      # The second zoom, and the point of it: a band at every depth at once,
      # rather than one subtree with its siblings gone.
      extent = session_id |> Sessions.subtree("0000") |> FlameGraph.layout()

      # A frame in the left half, deep enough that drilling to it would have
      # cost the reader every sibling around it.
      far_left =
        extent
        |> Enum.filter(&(&1.row >= 3 and &1.left + &1.width < 20.0))
        |> Enum.max_by(& &1.width)

      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#flame-range")
      assert has_element?(view, ~s(.flame-frame > rect[phx-value-key="#{far_left.key}"]))
      refute has_element?(view, "#range-fit"), "an unzoomed graph offered to un-zoom"

      render_hook(view, "window", %{"from" => 60.0, "to" => 100.0})

      refute has_element?(view, ~s(.flame-frame > rect[phx-value-key="#{far_left.key}"])),
             "a frame outside the range is still drawn"

      # Still the whole session, not a subtree of it: the root is on screen and
      # the trail did not move.
      assert has_element?(view, "#flame-trail")
      refute has_element?(view, "#zoom-out")
      assert has_element?(view, "#range-fit")
      # The reset says what it does, to a reader and to a screen reader —
      # not just an icon and a magnification.
      assert has_element?(view, "#range-fit", "Show all")
      assert has_element?(view, ~s(#range-fit[aria-label^="Show the whole range"]))

      view |> element("#range-fit") |> render_click()

      assert has_element?(view, ~s(.flame-frame > rect[phx-value-key="#{far_left.key}"])),
             "fit did not restore the extent"

      refute has_element?(view, "#range-fit")
    end

    test "a range the client sends out of bounds is clamped, not trusted",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      # Inverted and off both ends. Anything that divides by the span would
      # crash here rather than render.
      render_hook(view, "window", %{"from" => 400.0, "to" => -80.0})

      assert has_element?(view, "#flame-range")
      assert render(view) =~ "Accretion tree"
    end

    test "drilling into a subtree resets the range", %{conn: conn, session_id: session_id} do
      # The two zooms compose arithmetically but not in anyone's head: landing
      # in a new subtree already showing 3% of it, because that is where the
      # handles happened to be, reads as a bug.
      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")
      biggest = view |> carriers() |> Enum.max_by(& &1.self_tokens)

      render_hook(view, "window", %{"from" => 10.0, "to" => 20.0})
      assert has_element?(view, "#range-fit")

      # Via the table, which re-roots whatever the range happens to be showing.
      view |> element("#largest-#{biggest.id}-zoom") |> render_click()

      refute has_element?(view, "#range-fit"),
             "re-rooting kept the previous subtree's range"
    end

    test "the trail steps back one level, not only all the way out",
         %{conn: conn, session_id: session_id} do
      # A flame graph re-roots on click, so before the trail existed the only
      # way back from four levels down was the whole session.
      nodes = Sessions.subtree(session_id, "0000")
      deepest = Enum.max_by(nodes, & &1.depth)
      parent = Enum.find(nodes, &(&1.id == deepest.parent_id))

      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")

      view
      |> element(~s(.flame-frame > rect[phx-value-key="#{deepest.sort_key}"]))
      |> render_click()

      assert has_element?(view, crumb(parent)),
             "no crumb for the parent — the only way back is the root"

      view |> element(crumb(parent)) |> render_click()

      # Rooted on the parent now: it is where you are, not a way back to it.
      refute has_element?(view, crumb(parent))
      assert has_element?(view, ~s(.flame-frame > rect[phx-value-key="#{parent.sort_key}"]))

      assert has_element?(view, "#zoom-out"),
             "stepping back one level lost the way out to the whole session"
    end

    test "a largest frame with no page renders an inert cell, never a dead link",
         %{conn: conn, session_id: session_id} do
      # Only self-token carriers are listed — blocks and messages — and
      # those have no page (ADR-0064's entities-without-a-page), so the
      # identity cell is present and inert; a turn frame would anchor to its
      # timeline row through the same cell.
      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")
      biggest = view |> carriers() |> Enum.max_by(& &1.self_tokens)

      assert has_element?(view, "#largest-frames-row-#{biggest.id}")
      refute has_element?(view, "#{grid_row("largest-frames", biggest.id)} a")
      grid = GridHelpers.grid_id(view, "largest-frames")
      refute match?({:navigate, _}, Masu.Test.activate_row(view, grid, biggest.id))
    end

    test "the largest frames are readable without hovering anything",
         %{conn: conn, session_id: session_id} do
      # The palette's fills sit under 3:1 against the surface — they are tuned
      # for label contrast instead — and drawing them that way is conditional
      # on the numbers being reachable another way.
      {:ok, view, _html} = live_full_tree(conn, ~p"/sessions/#{session_id}?view=tree")
      biggest = view |> carriers() |> Enum.max_by(& &1.self_tokens)

      assert has_element?(view, grid_row("largest-frames", biggest.id))

      # And the table is a way into the graph, not just a readout beside it.
      view |> element("#largest-#{biggest.id}-zoom") |> render_click()
      assert has_element?(view, "#zoom-out")
    end
  end

  describe "unplaced attribution" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "defaults to placed widths while keeping the full remainder visible", %{
      conn: conn,
      session_id: id
    } do
      {:ok, view, _} = live(conn, ~p"/sessions/#{id}?view=tree")
      assert has_element?(view, "#include-unplaced[aria-pressed=false]")
      assert assigns(view).tree_accounting.total_tokens == 193_707
      assert assigns(view).tree_display_total == 38_550
      assert has_element?(view, ".flame-frame[data-kind=session][data-total='38550']")
      refute has_element?(view, ".flame-frame[data-kind=overhead]")
      refute Enum.any?(assigns(view).largest, &(&1.kind == "overhead"))
      assert has_element?(view, "#unplaced-summary", "155,157 tokens")
      assert has_element?(view, "#unplaced-tools", "151,029")
      assert has_element?(view, "#unplaced-system", "3,589")
      assert has_element?(view, "#unplaced-unmatched", "539")
    end

    test "including tokens recomputes geometry without changing billing or composition", %{
      conn: conn,
      session_id: id
    } do
      {:ok, view, _} = live(conn, ~p"/sessions/#{id}?view=tree")
      before = assigns(view)
      view |> element("#include-unplaced") |> render_click()
      included = assigns(view)
      assert included.tree_display_total == 193_707
      assert included.billing == before.billing
      assert included.composition == before.composition
      assert included.tree_accounting.nodes == before.tree_accounting.nodes
      assert Enum.any?(included.largest, &(&1.kind == "overhead"))
      assert Enum.any?(included.overview, &(&1.kind == "overhead"))
      assert has_element?(view, "#include-unplaced[aria-pressed=true]")
      assert has_element?(view, ".flame-frame[data-kind=session][data-share='100.0']")

      overhead = Enum.find(included.frames, &(&1.kind == "overhead"))
      render_click(view, "zoom", %{"key" => overhead.key})
      render_hook(view, "window", %{"from" => 20.0, "to" => 40.0})
      view |> element("#include-unplaced") |> render_click()
      assert assigns(view).window == FlameGraph.full_window()
      refute assigns(view).root_key == overhead.key
      refute Enum.any?(assigns(view).trail, &(&1.kind == "overhead"))
      refute Enum.any?(assigns(view).largest, &(&1.kind == "overhead"))
    end

    test "preference survives filters and refresh and does not reweight the Billed view", %{
      conn: conn,
      session_id: id
    } do
      {:ok, view, _} = live(conn, ~p"/sessions/#{id}?view=tree")
      render_click(view, "include_unplaced")
      view |> element("#tab-billed") |> render_click()
      expected = Billed.tree(id)
      assert assigns(view).billed.total_tokens == expected.total_tokens
      assert assigns(view).billed.cost_usd == expected.cost_usd
      refute has_element?(view, "#include-unplaced")
      assert assigns(view).root_key == "0000"
      view |> element("#tab-tree") |> render_click()
      assert has_element?(view, "#include-unplaced[aria-pressed=true]")
      send(view.pid, {:derived, %{session_id: id}})
      flush(view)
      drain_refresh(view)
      assert has_element?(view, "#include-unplaced[aria-pressed=true]")
      assert assigns(view).tree_display_total == assigns(view).tree_accounting.total_tokens
      render_patch(view, ~p"/sessions/#{id}?view=tree&status=gateway_error")
      assert has_element?(view, "#include-unplaced[aria-pressed=true]")
      assert assigns(view).tree_accounting.total_tokens == 0
      assert assigns(view).billing.requests == 0
      assert has_element?(view, "#tree-empty", "No matching attribution")
    end
  end

  test "all-residual and output-only sessions are explained without pretending analysis is pending",
       %{conn: conn} do
    id = seeded_session()
    {:ok, view, _} = live(conn, ~p"/sessions/#{id}?view=tree")
    assert has_element?(view, "#tree-unplaced-only")
    refute has_element?(view, "#tree-empty")
    refute has_element?(view, "#flame-graph")
    render_click(view, "include_unplaced")
    assert has_element?(view, "#flame-graph")
    assert assigns(view).tree_display_total == 135

    Repo.delete_all(from a in Ixway.Observe.TokenAttribution, where: a.direction == "input")
    send(view.pid, {:derived, %{session_id: id}})
    flush(view)
    drain_refresh(view)
    assert assigns(view).tree_accounting.total_tokens == 15
    assert has_element?(view, "#flame-graph")
    refute has_element?(view, "#tree-empty")
  end

  # The timeline is a peer view, not a re-weighting of the tree, so it is
  # asserted against requests rather than against flame nodes — including the
  # two things the tree cannot express at any weighting: that requests overlap,
  # and that a request is a wait followed by a generation.
  describe "the timeline" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "is a tab, and the URL carries which one", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#tab-tree[aria-selected='true']")
      assert has_element?(view, "#flame-graph")
      refute has_element?(view, "#waterfall")

      view |> element("#tab-timeline") |> render_click()

      assert has_element?(view, "#tab-timeline[aria-selected='true']")
      assert has_element?(view, "#waterfall")
      refute has_element?(view, "#flame-graph")

      # And it is linkable rather than only reachable by clicking.
      {:ok, direct, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      assert has_element?(direct, "#waterfall")

      # Three tabs. Path folded into the timeline; its content is asserted
      # under "the merged timeline".
      refute has_element?(view, "#tab-path")
      assert has_element?(view, "#tab-billed")
    end

    test "an unknown view falls back to the tree", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=nonsense")

      assert has_element?(view, "#tab-tree[aria-selected='true']")
      assert has_element?(view, "#flame-graph")
    end

    test "draws one bar per request, in its agent's lane",
         %{conn: conn, session_id: session_id} do
      timeline = Sessions.timeline(session_id)
      {bars, _hidden} = Waterfall.focus(Waterfall.layout(timeline) |> elem(0))

      assert length(bars) > 5

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for bar <- bars do
        assert has_element?(view, "#bar-#{bar.id}"), "request #{bar.id} is not drawn"
      end

      # Lanes are agents, and this corpus has more than one.
      assert length(timeline.lanes) > 1
    end

    test "a bar's split is measured, not assumed", %{conn: conn, session_id: session_id} do
      # A utility call is nearly all wait and a compaction nearly all
      # generation. They are the same shape on any chart that only plots
      # duration, which is why the split is the point.
      {bars, _} = Waterfall.layout(Sessions.timeline(session_id))

      measured = Enum.filter(bars, &(&1.complete? and &1.ttft_ms))
      assert measured != []

      assert Enum.all?(measured, &(&1.wait >= 0.0 and &1.wait <= 1.0)),
             "a wait fraction fell outside the bar it belongs to"

      assert Enum.any?(measured, &(&1.wait < 0.999)),
             "every bar is pure wait — the generation half is never drawn"

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      assert has_element?(view, "#slowest-requests")
    end

    test "the hover readout carries the other currency too",
         %{conn: conn, session_id: session_id} do
      # A reader moving between the tabs should not need two vocabularies: a
      # bar quotes the same token counts the flame graph does, against the
      # request they are a property of rather than the content.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for attribute <- ~w(data-tip-headline data-tip-sub data-tip-detail data-tip-extra) do
        assert has_element?(view, ".flame-frame[#{attribute}]"),
               "no bar carries #{attribute} — the hover readout renders that line empty"
      end

      # The hook finds its readout inside its own root, and the readout is a
      # manual popover: it opens in the top layer, so the panel around the
      # timeline cannot clip it.
      assert has_element?(view, ~s(#waterfall > [data-flame-tip][popover="manual"])),
             "the tooltip is not a child of the element the hook measures"

      # Tokens are the point of this one, so it is asserted on content rather
      # than on the attribute merely existing.
      priced =
        Sessions.timeline(session_id).requests
        |> Enum.find(&((&1.input_tokens || 0) > 0))

      assert priced, "corpus has no request with input tokens — the assertion below is vacuous"

      assert has_element?(
               view,
               "#bar-#{priced.id}[data-tip-note*='#{delimit(priced.input_tokens)} in']"
             ),
             "a bar does not quote its own token usage"
    end

    test "the slowest table is the accessible way into a request",
         %{conn: conn, session_id: session_id} do
      # The bars keep their click; the table beneath the chart carries the
      # anchor (ADR-0064's rule for chart marks): the class cell links and
      # the row navigates to the same page.
      {bars, _hidden} = Waterfall.layout(Sessions.timeline(session_id))
      bar = Enum.max_by(bars, & &1.ms)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      href = "/requests/#{bar.id}?via=sessions"

      assert has_element?(
               view,
               ~s(#slowest-requests-row-#{bar.id} a[data-row-link][href="#{href}"])
             )

      refute has_element?(view, "#{grid_row("slowest-requests", bar.id)}[phx-click]")

      {:error, {:live_redirect, %{to: ^href}}} =
        view |> element("#slowest-requests-row-#{bar.id} a") |> render_click()

      # Activating the row anywhere opens the same request.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      grid = GridHelpers.grid_id(view, "slowest-requests")
      assert Masu.Test.activate_row(view, grid, bar.id) == {:navigate, href}

      {:ok, request, _html} = live(conn, href)
      assert has_element?(request, "#whole-session[href='/sessions/#{session_id}?via=sessions']")
    end

    test "clicking a request opens it rather than crashing the view",
         %{conn: conn, session_id: session_id} do
      # `phx-click` was wired with no handler behind it, so every click raised,
      # the LiveView died and the browser reconnected — which reads as the page
      # resetting rather than as an error.
      {bars, _hidden} = Waterfall.layout(Sessions.timeline(session_id))
      bar = hd(bars)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element("#bar-#{bar.id}") |> render_click()

      assert to == "/requests/#{bar.id}?via=sessions"
    end

    test "reports overlap, which the tree cannot", %{conn: conn, session_id: session_id} do
      timeline = Sessions.timeline(session_id)

      assert timeline.peak >= 1

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      html = render(view)
      assert html =~ "Peak in flight"
      assert html =~ "Overcommit"
    end

    test "the range narrows the timeline too", %{conn: conn, session_id: session_id} do
      {bars, _} = Waterfall.layout(Sessions.timeline(session_id))
      early = Enum.min_by(bars, & &1.left)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      assert has_element?(view, "#bar-#{early.id}")

      render_hook(view, "window", %{"from" => 80.0, "to" => 100.0})

      refute has_element?(view, "#bar-#{early.id}"),
             "a request outside the range is still drawn"

      assert has_element?(view, "#range-fit")
    end

    test "switching tabs resets the range rather than reinterpreting it",
         %{conn: conn, session_id: session_id} do
      # The window is a percentage of attributed tokens on one tab and of wall
      # clock on the other. Carrying it across silently means something else.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      render_hook(view, "window", %{"from" => 10.0, "to" => 20.0})
      assert has_element?(view, "#range-fit")

      view |> element("#tab-tree") |> render_click()

      refute has_element?(view, "#range-fit"),
             "the timeline's range survived into the flame graph"
    end
  end

  # The header states what the whole session cost — the priced
  # total and the unpriced requests beside it, never an unpriced $0.
  describe "the session's identifiers in the header" do
    test "the chip is labelled as the client's session id, not mistaken for this page's id", %{
      conn: conn
    } do
      session_id = seeded_session()
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}")

      # The header shows the session id the client sent; the URL carries the derived
      # session's own UUID. Two identifiers, so the chip must say which it is.
      assert has_element?(view, "#session-header #session-client-session-id", "Client session id")
      key = Sessions.get(session_id).asserted_key
      refute key == session_id

      assert has_element?(
               view,
               "#session-header #session-client-session-id",
               String.slice(key, 0, 12)
             )
    end
  end

  describe "the session's cost in the header" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    defp price!(request_id, amount) do
      Repo.update_all(
        from(r in RequestRecord, where: r.id == ^request_id),
        set: [cost_usd: Decimal.new(amount), unpriced: false]
      )
    end

    test "nothing priced reads UNPRICED with the count, never $0", %{
      conn: conn,
      session_id: session_id
    } do
      # Every corpus request is unpriced.
      total = Sessions.request_count(session_id)
      assert total > 1

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#session-cost .badge", "UNPRICED")
      assert has_element?(view, "#session-cost-unpriced", "#{total} unpriced requests")
      refute has_element?(view, "#session-cost", "$0")
      refute has_element?(view, "#session-cost", "not included")

      href = "/requests?cost=unpriced&session=#{session_id}&via=sessions&window=all"
      assert has_element?(view, ~s(a#session-cost-unpriced[href="#{href}"]))
    end

    test "a priced total leaves the unpriced out and says how many", %{
      conn: conn,
      session_id: session_id
    } do
      [first | rest] = Ledger.recent(derived_session_id: session_id, limit: 500)
      price!(first.id, "1.25")

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#session-cost", "$1.25")
      assert has_element?(view, "#session-cost-unpriced", "#{length(rest)} unpriced")
      assert has_element?(view, "#session-cost", "not included")
      refute has_element?(view, "#session-cost .badge", "UNPRICED")
    end

    test "it is the whole session's, whatever the table is filtered to", %{
      conn: conn,
      session_id: session_id
    } do
      [first | _rest] = Ledger.recent(derived_session_id: session_id, limit: 500)
      price!(first.id, "1.25")

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=gateway_error")

      assert has_element?(view, "#session-requests-empty")
      assert has_element?(view, "#session-cost", "$1.25")
    end

    test "it is read with the session: at mount and on a live refresh, never per tab", %{
      conn: conn,
      session_id: session_id
    } do
      {view, reads} =
        with_reads(:session_totals, fn ->
          {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
          view
        end)

      # The dead render and the connected mount.
      assert reads == 2

      {_html, reads} =
        with_reads(:session_totals, fn ->
          view |> element("#tab-timeline") |> render_click()
          view |> element("#tab-billed") |> render_click()
          render_patch(view, ~p"/sessions/#{session_id}?view=billed&status=ok")
        end)

      assert reads == 0

      [first | _rest] = Ledger.recent(derived_session_id: session_id, limit: 500)
      price!(first.id, "1.25")

      assert {:ok, 1} = with_reads(:session_totals, fn -> drain_refresh(view) end)
      assert has_element?(view, "#session-cost", "$1.25")
    end
  end

  test "tab navigation reuses the session summary until a live refresh", %{conn: conn} do
    id = seeded_session()
    {:ok, view, _html} = live(conn, ~p"/sessions/#{id}?view=timeline")
    counter = :counters.new(1, [:atomics])
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, meta, {pid, counts} ->
        if self() == pid and meta[:source] == "labeled_sessions", do: :counters.add(counts, 1, 1)
      end,
      {view.pid, counter}
    )

    try do
      for tab <- ~w(tree billed replay timeline tree billed replay timeline) do
        view |> element("#tab-#{tab}") |> render_click()
      end

      assert :counters.get(counter, 1) == 0
      drain_refresh(view)
      assert :counters.get(counter, 1) > 0
    after
      :telemetry.detach(handler)
    end
  end

  # `fun`'s result, and how many times a tagged read ran inside it, by the
  # `telemetry_options` seam — `count_path_reads/1`'s mechanism for any tag.
  defp with_reads(tag, fun) do
    parent = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if Keyword.get(meta[:options] || [], tag), do: send(parent, {:tagged_read, handler})
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

    {result, drain_reads(handler, 0)}
  end

  defp drain_reads(handler, acc) do
    receive do
      {:tagged_read, ^handler} -> drain_reads(handler, acc + 1)
    after
      50 -> acc
    end
  end

  defp crumb(node), do: "#flame-trail button[phx-value-key='#{node.sort_key}']"

  defp carriers(view), do: assigns(view).largest

  test "the explanation is current despite a numeric flame-node cache", %{conn: conn} do
    session_id = seeded_session()

    Repo.update_all(from(n in Ixway.Observe.FlameNode, where: n.session_id == ^session_id),
      set: [self_tokens: 0, total_tokens: 0]
    )

    {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
    assert assigns(view).tree_accounting.total_tokens == 135
    assert has_element?(view, "#unplaced-summary", "135 tokens")
    nodes = assigns(view).tree_accounting.nodes
    render_click(view, "include_unplaced")
    assert assigns(view).tree_accounting.nodes == nodes
  end

  test "an unknown session redirects rather than crashing", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/sessions"}}} =
             live(conn, ~p"/sessions/#{Ecto.UUID.generate()}")
  end
end
