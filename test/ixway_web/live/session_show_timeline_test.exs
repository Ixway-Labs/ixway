defmodule IxwayWeb.SessionShowTimelineTest do
  @moduledoc "Interleaving requests and labeled turns, replay and navigation."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Extract, Session, SessionAgents, Sessions, ToolCall, ToolCalls}

  alias Ixway.Observe.Extract.{
    CallSelection,
    Eligibility,
    Insights,
    LabeledTurn,
    Taxonomy,
    TurnInsight,
    Worker
  }

  alias Ixway.Repo
  alias IxwayWeb.{Drill, Metric, Terms, Waterfall}

  setup_all do
    %{
      tree_snapshot: Ixway.TreeSnapshot.build(tree: true),
      content_snapshot: Ixway.TreeSnapshot.build(store_content: true)
    }
  end

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  # The Path tab folded into Timeline. Each assertion below preserves a detail
  # of the earlier view on `?view=timeline`, over the same labeled corpus as
  # the turn-insight tests.
  describe "the merged timeline" do
    setup %{content_snapshot: snapshot} do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: Ixway.ExtractStubBackend)

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      session_id = Ixway.TreeSnapshot.restore(snapshot)

      for turn_id <- Eligibility.eligible_turn_ids() do
        :ok =
          Worker.perform(%Oban.Job{
            args: Extract.automatic_args(%{"turn_id" => turn_id})
          })
      end

      for call <- CallSelection.selected_calls() do
        :ok =
          Worker.perform(%Oban.Job{
            args: Extract.automatic_args(%{"tool_call_id" => call.id})
          })
      end

      %{session_id: session_id, path: Insights.session_path(session_id)}
    end

    # The shape strip re-laid on the bars' axis,
    # one cell per timed turn, with the readout the bars already have.
    test "the turn band draws one cell per timed turn, in the bars' own hook", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#waterfall #turn-band")

      cells =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#waterfall [data-turn-id]")

      assert path.coverage.measured > 0
      assert Enum.count(cells) == path.coverage.measured

      for turn <- path.turns, turn.requests do
        assert has_element?(
                 view,
                 ~s(#turn-#{turn.turn_id}[data-turn-id="#{turn.turn_id}"][data-tip-headline="#{turn.summary}"])
               ),
               "turn #{turn.turn_id} has no cell quoting its summary"

        assert has_element?(view, ~s(#turn-#{turn.turn_id}[data-tip-sub="fix · software"]))

        assert has_element?(
                 view,
                 ~s(#turn-#{turn.turn_id}[data-tip-detail*="#{turn.requests} req"])
               )

        assert has_element?(view, ~s(#turn-#{turn.turn_id}[data-flame-frame]))
      end

      # The corpus has two agents, so the band is per lane: a cell sits in
      # its own agent's lane rather than every cell on one strip.
      rows =
        cells
        |> Enum.map(&LazyHTML.attribute(&1, "data-lane"))
        |> List.flatten()
        |> Enum.uniq()

      assert length(rows) > 1, "two agents' turns were drawn on one band"

      # The legend names the activities present in the band.
      assert has_element?(view, "#timeline-legend", "fix")

      # A cell is an anchor: it names a ledger row that exists on the page.
      for turn <- path.turns, turn.requests do
        assert has_element?(view, ~s(#turn-#{turn.turn_id}[phx-value-turn="#{turn.turn_id}"]))
        assert has_element?(view, "#turn-insight-#{turn.turn_id}")
      end
    end

    # Timeline's four stats and Path's coverage,
    # provenance and products lines, one strip.
    test "the summary strip carries both tabs' figures", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for label <- ["Wall clock", "Upstream work", "Overcommit", "Peak in flight"] do
        assert has_element?(view, "#session-timeline-stats", label)
      end

      assert has_element?(view, "#session-timeline-stats #path-coverage", "8 turns")
      assert has_element?(view, "#path-coverage", "8 labeled")
      assert has_element?(view, "#session-timeline-stats #path-products")
      assert has_element?(view, "#path-product-answer", "4")
      assert has_element?(view, "#path-provenance", "labeled by stub-model-v1")
      assert has_element?(view, "#path-provenance", "taxonomy #{Taxonomy.version()}")
      refute has_element?(view, "#path-mixed-provenance")

      # The Slowest table is still under the waterfall,
      # and the filter-scope alert still says what the timeline shows.
      assert has_element?(view, "#slowest-requests")

      {:ok, filtered, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline&status=ok")

      assert has_element?(
               filtered,
               "#session-filter-scope",
               "The timeline and the Requests table"
             )
    end

    # More than one model or taxonomy is several measurements,
    # and the page says so rather than presenting the mix as one.
    test "mixed provenance is flagged on the strip", %{conn: conn, session_id: session_id} do
      one = Repo.one!(from ti in TurnInsight, limit: 1, select: ti.id)

      Repo.update_all(from(ti in TurnInsight, where: ti.id == ^one),
        set: [model_id: "another-model"]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      assert has_element?(view, "#path-mixed-provenance")
    end

    # The ledger, verbatim from the Path tab, under the
    # waterfall.
    test "the ledger keeps every turn row, its phases, and its anchors", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#session-path")

      rows = ledger_rows(path)
      assert count_elements(view, ~s(#session-path li[id^="turn-insight-"])) == length(rows)
      assert_every_turn_anchored(view, path)

      # Phase header: swatch, `activity · domain`, `N turns · N req · tokens`.
      # The count is turns, not rows: a folded row counts every turn under it.
      assert has_element?(view, "#phase-0 header", "fix · software")
      assert has_element?(view, "#phase-0 header", "8 turns")
      assert has_element?(view, "#phase-0 header", "req")

      for turn <- rows do
        row = "#turn-insight-#{turn.turn_id}"
        # Summary prose at full width, loop depth, billed tokens.
        assert has_element?(view, "#{row} p", turn.summary)
        assert has_element?(view, row, "#{turn.requests} req")

        if turn.agent_kind == "subagent" do
          assert has_element?(view, "#turn-agent-#{turn.turn_id}", "subagent")
        end

        # Calls: one line per call, under a summary naming the tools.
        if turn.calls != [] do
          assert has_element?(
                   view,
                   "#turn-calls-#{turn.turn_id} .ix-disclosure-count",
                   "#{length(turn.calls)}"
                 )
        end

        # Product badges.
        for product <- turn.products do
          assert has_element?(
                   view,
                   ~s(#{row} [title="#{product.title}"]),
                   Terms.humanize(product.kind)
                 )
        end
      end

      # Keyword badges — the stub labels keywords on every turn.
      assert has_element?(view, ~s(#session-path li[id^="turn-insight-"] .badge-ghost))
    end

    # A phase whose activity already happened and was left.
    test "a phase the session came back to is marked returned", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      middle = Enum.at(path.turns, 2)

      insight_id =
        Repo.one!(
          from lt in LabeledTurn,
            where: lt.turn_id == type(^middle.turn_id, :binary_id),
            select: lt.turn_insight_id
        )

      Repo.update_all(from(ti in TurnInsight, where: ti.id == ^insight_id),
        set: [activity: "diagnose"]
      )

      phases = Insights.phases(Insights.session_path(session_id).turns)
      returned = Enum.count(phases, & &1.returned?)
      assert returned > 0, "the relabel did not produce a return — the assertion below is vacuous"

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      badges =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#session-path .badge-warning")
        |> Enum.filter(&(LazyHTML.text(&1) =~ "returned"))

      assert Enum.count(badges) == returned
      assert has_element?(view, "#timeline-legend", "diagnose")
    end

    # A turn no request carried is `— not timed`, never `0 req`.
    test "a turn no request placed in time says so", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      last = List.last(path.turns)
      assert last.requests, "the corpus's last turn is already untimed"

      unserve_last_turn!(path)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#path-coverage", "1 not timed")

      # The row is under the grouped "not timed" line, closed until asked.
      view |> element("#toggle-path-untimed") |> render_click()
      assert has_element?(view, "#turn-insight-#{last.turn_id}", "— not timed")

      refute has_element?(view, "#turn-#{last.turn_id}[data-turn-id]"),
             "an un-timed turn has no place on a clock, but was drawn on the band"
    end

    # Per request, folded under the turn it served:
    # the timing that lived only in bar tooltips and the Slowest table, read
    # off the same bar maps the waterfall draws.
    test "a turn opens to the requests that served it, with the timing the bars carry", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn = path |> ledger_rows() |> Enum.max_by(& &1.requests)
      assert turn.requests > 1, "no turn with a loop to open — the row count below is vacuous"

      {bars, _extent} = Waterfall.layout(Sessions.timeline(session_id))
      bars = Map.new(bars, &{&1.id, &1})

      # One serving request broke the prefix chain onto a cold cache. Both
      # facts are already on the `matching` rows, so the badges cost no query.
      [marked | _rest] = turn.request_ids

      # A broken chain has no parent (the `prefix_exclusive` constraint), so the
      # marked request is detached as well as labelled.
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == type(^marked, :binary_id)),
        set: [
          prefix_parent_id: nil,
          prefix_delta: nil,
          prefix_break: "system_change",
          cache_miss_class: "cold_start"
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      # Compact by default: the disclosure is the row's loop-depth count,
      # stated once, until asked.
      assert has_element?(
               view,
               "#toggle-turn-requests-#{turn.turn_id}",
               "#{turn.requests} req"
             )

      refute has_element?(view, "#turn-requests-#{turn.turn_id}")

      view |> element("#toggle-turn-requests-#{turn.turn_id}") |> render_click()
      assert has_element?(view, "#turn-requests-#{turn.turn_id}")

      rows =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#turn-requests-#{turn.turn_id} [id^="served-request-"]))

      assert Enum.count(rows) == length(turn.request_ids)

      for id <- turn.request_ids do
        bar = Map.fetch!(bars, id)
        row = "#served-request-#{id}"

        assert has_element?(view, row, Waterfall.headline(bar))
        assert has_element?(view, row, Waterfall.split_phrase(bar))
        # The default clock is elapsed — "four minutes in", not a date.
        assert has_element?(view, row, Waterfall.elapsed(bar.started_ms))
        # The class reads as a word, with its meaning on hover.
        assert has_element?(view, row, Terms.label(:request_class, bar.class))

        assert has_element?(
                 view,
                 ~s(#{row} [data-tip="#{Terms.definition(:request_class, bar.class)}"])
               )

        assert has_element?(view, ~s(#{row} a[href="/requests/#{id}?via=sessions"]), "Inspect")

        if phrase = Waterfall.tokens_phrase(bar) do
          assert has_element?(view, row, phrase)
        end
      end

      assert has_element?(view, "#served-request-#{marked} .badge-warning", "system_change")
      assert has_element?(view, "#served-request-#{marked} .badge", "cold_start")

      # And folds again.
      view |> element("#toggle-turn-requests-#{turn.turn_id}") |> render_click()
      refute has_element?(view, "#turn-requests-#{turn.turn_id}")
    end

    test "the clock toggle re-reads the axis and the request rows as clock time", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn = path.turns |> Enum.filter(& &1.requests) |> Enum.max_by(& &1.requests)

      {bars, _extent} = Waterfall.layout(Sessions.timeline(session_id))
      bar = Enum.find(bars, &(&1.id in turn.request_ids))
      assert bar

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      view |> element("#toggle-turn-requests-#{turn.turn_id}") |> render_click()

      # Elapsed is the default, and the caption says what the axis counts.
      assert has_element?(view, "#clock-elapsed[aria-pressed='true']")
      assert has_element?(view, "#timeline-clock-caption", "elapsed from the first dispatch")
      assert has_element?(view, "#served-request-#{bar.id}", Waterfall.elapsed(bar.started_ms))
      refute has_element?(view, "#served-request-#{bar.id}", "UTC")
      refute has_element?(view, ~s(#served-request-#{bar.id} time))

      # Clock: the same rows, dated through the shared localised form (the
      # browser localises the `<time>`; the server text is UTC and says so).
      view |> element("#clock-local") |> render_click()
      assert has_element?(view, "#clock-local[aria-pressed='true']")
      refute has_element?(view, "#clock-utc")
      assert has_element?(view, "#timeline-clock-caption", "your time zone")

      assert has_element?(
               view,
               ~s(#served-request-#{bar.id} time[data-local-time="second"][datetime="#{DateTime.to_iso8601(bar.requested_at)}"]),
               IxwayWeb.TimeText.format(bar.requested_at, :second)
             )

      origin = Waterfall.origin(Sessions.timeline(session_id))
      assert origin

      assert has_element?(
               view,
               ~s(#waterfall time[data-local-time="clock"]),
               Calendar.strftime(origin, "%H:%M:%S")
             )

      # Back to elapsed, and the dates are gone again.
      view |> element("#clock-elapsed") |> render_click()
      assert has_element?(view, "#served-request-#{bar.id}", Waterfall.elapsed(bar.started_ms))
    end

    test "each lane is named for its agent's task, under the agent that spawned it", %{
      conn: conn,
      session_id: session_id
    } do
      roster = SessionAgents.roster(session_id)
      assert Enum.any?(roster, & &1.title), "no titled agent — the lane assertions are vacuous"

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      # Lanes follow the spawn tree, so lane i is roster member i.
      for {member, index} <- Enum.with_index(roster) do
        assert has_element?(view, "#waterfall #lane-#{index}", member.label)

        assert has_element?(
                 view,
                 ~s(#waterfall #lane-#{index}[style*="padding-left: #{member.depth * 10}px"])
               )
      end

      refute has_element?(view, "#waterfall #lane-1", "subagent")
    end

    # A subagent turn that only talked. Every subagent turn in the corpus did
    # work, so one loses the calls it issued and is relabeled as a status
    # exchange.
    defp make_check_in!(path) do
      turn = Enum.find(path.turns, &(&1.agent_kind == "subagent" and &1.products == []))
      assert turn, "no subagent turn in the corpus — the check-in tests are vacuous"

      call_ids = Enum.map(turn.calls, & &1.id)
      Repo.delete_all(from t in ToolCall, where: t.id in ^call_ids)

      insight_ids =
        Repo.all(
          from lt in LabeledTurn, where: lt.turn_id == ^turn.turn_id, select: lt.turn_insight_id
        )

      Repo.update_all(from(ti in TurnInsight, where: ti.id in ^insight_ids),
        set: [activity: "converse", summary: "Reported its progress when asked."]
      )

      turn.turn_id
    end

    test "check-ins are set aside and counted, and come back on request", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn_id = make_check_in!(path)
      count = Enum.count(Insights.session_path(session_id).turns, &Insights.check_in?/1)
      assert count > 0

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      refute has_element?(view, "#turn-insight-#{turn_id}")
      refute has_element?(view, ~s(#turn-band [data-turn-id="#{turn_id}"]))

      assert has_element?(
               view,
               "#toggle-check-ins[aria-pressed='false']",
               "#{count} #{if count == 1, do: "check-in", else: "check-ins"}"
             )

      view |> element("#toggle-check-ins") |> render_click()

      assert has_element?(view, "#toggle-check-ins[aria-pressed='true']")
      assert has_element?(view, "#turn-insight-#{turn_id}", "Reported its progress when asked.")
      assert has_element?(view, ~s(#turn-band [data-turn-id="#{turn_id}"]))

      view |> element("#toggle-check-ins") |> render_click()
      refute has_element?(view, "#turn-insight-#{turn_id}")
    end

    test "a link to a check-in shows the check-ins rather than a missing row", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn_id = make_check_in!(path)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline&turn=#{turn_id}")

      assert has_element?(view, "#toggle-check-ins[aria-pressed='true']")
      assert has_element?(view, ~s(#turn-insight-#{turn_id}[aria-current="true"]))
    end

    test "the replay's HTTP shell leaves path reads to the connected hook", %{
      conn: conn,
      session_id: session_id
    } do
      url = ~p"/sessions/#{session_id}?view=replay"

      assert count_path_reads(fn ->
               assert html_response(get(conn, url), 200) =~ ~s(id="session-replay")
             end) == 0
    end

    test "the replay tab mounts its hook and is sent the session's cast and events once", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=replay")

      assert has_element?(view, ~s(#tab-replay[aria-selected="true"]))

      assert has_element?(
               view,
               ~s(#session-replay[phx-hook="SessionReplay"][phx-update="ignore"])
             )

      assert_push_event(view, "replay_data", payload)

      # The single-agent view rides in the same frame, closed until an agent
      # is opened, and every request carries the profile it splits time by.
      assert has_element?(view, "#session-replay [data-replay-anatomy][hidden]")
      assert has_element?(view, "#session-replay [data-anatomy-ribbon]")

      # The graph: a zoomable viewport with its controls and the legend for
      # what its marks mean when zoomed out.
      assert has_element?(view, "#session-replay [data-replay-graph-box] [data-replay-graph]")
      assert has_element?(view, "#session-replay [data-graph-legend]")

      # Expand lays the replay over the window, from the graph's own toolbar
      # and from the playback controls; its state lives on the frame inside
      # the hooked element, which a patch never rewrites.
      assert has_element?(view, "#session-replay > [data-replay-frame]")
      assert count_elements(view, "#session-replay [data-replay-expand]") == 2

      for zoom <- ~w(in out fit),
          do: assert(has_element?(view, ~s(#session-replay [data-graph-zoom="#{zoom}"])))

      assert Enum.all?(payload.requests, &(length(&1) == 15))

      roster = SessionAgents.roster(session_id)
      assert Enum.map(payload.agents, & &1.label) == Enum.map(roster, & &1.label)
      assert payload.agents |> Enum.map(& &1.depth) == Enum.map(roster, & &1.depth)

      requests = Sessions.timeline(session_id).requests
      assert length(payload.requests) == length(requests)
      assert payload.span_ms > 0

      # The corpus has no output walks, so no call is placed in time and none
      # is sent; `SessionReplayTest` covers the calls that are.
      placed = ToolCalls.for_session(session_id) |> Enum.filter(& &1.issued_at)
      assert length(payload.calls) == length(placed)

      timed = Enum.filter(path.turns, & &1.started_at)
      assert length(payload.turns) == length(timed)

      assert Enum.map(payload.turns, &Enum.at(&1, 7)) |> MapSet.new() ==
               MapSet.new(timed, & &1.turn_id)

      # A refresh that finds nothing new sends nothing; leaving and coming
      # back sends it again, because the hook it reached is gone.
      drain_refresh(view)
      refute_push_event(view, "replay_data", _payload, 50)

      render_patch(view, ~p"/sessions/#{session_id}?view=timeline")
      render_patch(view, ~p"/sessions/#{session_id}?view=replay")
      assert_push_event(view, "replay_data", _payload)
    end

    test "a subagent's turns sit under the call that spawned them", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      subagent_turns = path |> ledger_rows() |> Enum.filter(&(&1.agent_kind == "subagent"))
      assert subagent_turns != [], "no subagent turn — the assertions below are vacuous"
      roster = Map.new(SessionAgents.roster(session_id), &{&1.id, &1})

      spawning =
        session_id
        |> ToolCalls.for_session()
        |> Enum.filter(& &1.spawned_agent_id)
        |> Map.new(&{&1.spawned_agent_id, &1})

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for turn <- subagent_turns do
        row = "#turn-insight-#{turn.turn_id}"

        # Indented under a rule, not merely badged at the end of a line.
        assert has_element?(view, ~s(#{row}[data-agent-kind="subagent"].border-l-2))

        # Named: which subagent — by the task its spawn call stated, with its
        # goal on hover — and which call asked for it.
        assert has_element?(view, "#turn-agent-#{turn.turn_id}", "subagent")
        title = roster[turn.agent_id].title
        assert title, "the corpus spawn states a description — the title assertions are vacuous"
        assert has_element?(view, "#turn-agent-#{turn.turn_id}", title)

        # Hovering the title gives the whole brief the spawn call stated.
        goal = roster[turn.agent_id].goal
        assert goal, "the corpus spawn states a brief — the goal assertion is vacuous"

        assert view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#turn-agent-#{turn.turn_id} span.font-medium")
               |> LazyHTML.attribute("title") == ["Goal: " <> goal]

        call = Map.fetch!(spawning, turn.agent_id)

        assert has_element?(
                 view,
                 ~s(#turn-agent-#{turn.turn_id} a[href="#{Drill.to({:session, session_id, call: call.id}, %{via: :sessions})}"]),
                 call.tool_name
               )
      end

      # A main-thread turn carries none of it.
      main = Enum.find(path.turns, &(&1.agent_kind != "subagent"))
      assert main
      refute has_element?(view, "#turn-agent-#{main.turn_id}")
      refute has_element?(view, ~s(#turn-insight-#{main.turn_id}.border-l-2))

      # And the legend says what the indent means.
      assert has_element?(view, "#timeline-legend-subagent", "subagent")
    end

    test "the density toggle opens every disclosure on the page, and is remembered", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      timed = path |> ledger_rows() |> length()

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#density-compact[aria-pressed='true']")
      refute has_element?(view, ~s([id^="turn-requests-"]))

      view |> element("#density-detailed") |> render_click()
      assert has_element?(view, "#density-detailed[aria-pressed='true']")
      assert count_elements(view, ~s([id^="turn-requests-"])) == timed

      # A live refresh re-queries the page and keeps how the reader had it.
      drain_refresh(view)
      assert count_elements(view, ~s([id^="turn-requests-"])) == timed

      view |> element("#density-compact") |> render_click()
      refute has_element?(view, ~s([id^="turn-requests-"]))
    end

    # The two grouped rows: what the turn spine cannot place, in words. The
    # second is the one element with no equivalent on either tab before —
    # a view that lists turns *and* requests has to say where the rest went.
    test "what the turn spine cannot place is stated in words", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      last = List.last(path.turns)

      unserve_last_turn!(path)

      placed =
        Insights.session_path(session_id).turns
        |> Enum.flat_map(&(&1.request_ids || []))
        |> MapSet.new()

      outside =
        Enum.reject(Sessions.timeline(session_id).requests, &MapSet.member?(placed, &1.id))

      utility = Enum.count(outside, &(&1.class == "utility"))
      assert outside != [], "every corpus request serves a turn — the row below is vacuous"
      assert utility > 0

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(
               view,
               "#path-untimed",
               "1 turn not timed — no request carried its boundary"
             )

      refute has_element?(view, "#path-untimed-turns")
      view |> element("#toggle-path-untimed") |> render_click()

      assert has_element?(
               view,
               "#path-untimed-turns #turn-insight-#{last.turn_id}",
               "— not timed"
             )

      refute has_element?(view, ~s(#session-path section [id="turn-insight-#{last.turn_id}"])),
             "an un-timed turn is in a phase as well as the grouped row"

      assert has_element?(view, "#path-outside", "#{length(outside)} requests outside any turn")
      assert has_element?(view, "#path-outside", "#{utility} utility")
      assert has_element?(view, "#path-outside", "#{length(outside) - utility} unplaced")

      view |> element("#toggle-path-outside") |> render_click()

      for request <- outside do
        assert has_element?(view, "#path-outside-requests #served-request-#{request.id}")
      end
    end

    # Each call a turn issued is a line under it, drilling to the call's row.
    test "a turn lists its calls, each drilling to the tool-call table", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn = Enum.find(path.turns, &(&1.calls != []))

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      for call <- Enum.take(turn.calls, 24) do
        assert has_element?(
                 view,
                 ~s(#turn-calls-#{turn.turn_id}-#{call.id} a[href*="call=#{call.id}"])
               )
      end
    end

    # `?turn=` is the session turn address: the fragment alone never
    # reaches the server, so a link to a turn past ledger page one was a
    # dead scroll. The param pages the ledger to the row and marks it.
    test "the turn address marks the row, and a band cell patches to it", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      turn = Enum.find(path.turns, & &1.requests)
      other = Enum.find(path.turns, &(&1.requests && &1.turn_id != turn.turn_id))

      {:ok, view, _html} =
        live(conn, ~p"/sessions/#{session_id}?view=timeline&turn=#{turn.turn_id}")

      assert has_element?(view, ~s(#turn-insight-#{turn.turn_id}[aria-current="true"]))
      refute has_element?(view, ~s(#turn-insight-#{other.turn_id}[aria-current]))
      assert assigns(view).turn == turn.turn_id

      # A cell on the band is a click to the row, through the URL.
      view |> element("#turn-#{other.turn_id}") |> render_click()

      assert_patched(
        view,
        ~p"/sessions/#{session_id}?turn=#{other.turn_id}&via=sessions&view=timeline"
      )

      assert has_element?(view, ~s(#turn-insight-#{other.turn_id}[aria-current="true"]))
      refute has_element?(view, ~s(#turn-insight-#{turn.turn_id}[aria-current]))

      # And the alias carries it across, so `/insights`' existing links land.
      render_patch(view, ~p"/sessions/#{session_id}?view=path&turn=#{turn.turn_id}")

      assert_patched(
        view,
        ~p"/sessions/#{session_id}?turn=#{turn.turn_id}&via=sessions&view=timeline"
      )

      assert has_element?(view, ~s(#turn-insight-#{turn.turn_id}[aria-current="true"]))
    end

    test "the turn address opens the grouped row an un-timed turn is under", %{
      conn: conn,
      session_id: session_id,
      path: path
    } do
      last = List.last(path.turns)

      unserve_last_turn!(path)

      {:ok, view, _html} =
        live(conn, ~p"/sessions/#{session_id}?view=timeline&turn=#{last.turn_id}")

      assert has_element?(
               view,
               ~s(#path-untimed-turns #turn-insight-#{last.turn_id}[aria-current="true"])
             )
    end

    # `session_path/1` was kept off the 400ms refresh path for a reason —
    # it is an expensive read on a long session, nearly all of it
    # `turn_spans/2` — and the merge must not put it back. Turns and labels
    # change on derivation, not on settlement, an in-flight open or close, or
    # the one-second tick.
    test "the path is re-read on derivation, and on nothing else", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      asserted_key = Sessions.get(session_id).asserted_key

      bump_request_count(session_id, 99)

      settled =
        count_path_reads(fn ->
          send(view.pid, {:gateway_request, %{session_id: asserted_key}})
          await_request_count(view, 99)
        end)

      assert settled == 0, "a settlement re-read the session path"

      ticked =
        count_path_reads(fn ->
          send(view.pid, :timeline_tick)
          flush(view)
        end)

      assert ticked == 0, "the in-flight tick re-read the session path"

      ranged =
        count_path_reads(fn ->
          render_hook(view, "window", %{"from" => 10.0, "to" => 90.0})
        end)

      assert ranged == 0, "narrowing the range re-read the session path"

      derived =
        count_path_reads(fn ->
          send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: session_id}})
          flush(view)
          drain_refresh(view)
        end)

      assert derived == 1, "a derivation did not re-read the session path exactly once"

      # A derivation seen while on another tab is not lost: the next visit
      # to the timeline reads the path again, once.
      view |> element("#tab-tree") |> render_click()

      on_tree =
        count_path_reads(fn ->
          send(view.pid, {:derived, %{request_id: Ecto.UUID.generate(), session_id: session_id}})
          flush(view)
          drain_refresh(view)
        end)

      assert on_tree == 0, "the tree tab paid for the path read"

      back =
        count_path_reads(fn ->
          view |> element("#tab-timeline") |> render_click()
        end)

      assert back == 1

      again = count_path_reads(fn -> view |> element("#tab-tree") |> render_click() end)

      again =
        again + count_path_reads(fn -> view |> element("#tab-timeline") |> render_click() end)

      assert again == 0, "a tab switch with nothing derived in between re-read the path"
    end

    # A session with requests but no turns keeps the
    # waterfall and says the ledger is empty.
    test "no turns is an empty ledger, not a missing one", %{conn: conn} do
      Repo.delete_all(LabeledTurn)
      Repo.update_all(Ixway.Observe.Message, set: [turn_boundary: false])
      session_id = Repo.one!(from s in Session, select: type(s.id, Ecto.UUID))

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#waterfall")
      refute has_element?(view, "#turn-band")
      assert has_element?(view, "#path-empty", "No turns recorded")
      assert has_element?(view, "#path-coverage", "0 turns")
      assert has_element?(view, "#path-products-empty")
    end
  end

  # The ledger's rows as the page builds them: timed turns, check-ins aside,
  # in phases, each phase's repeats folded.
  defp ledger_rows(path) do
    path.turns
    |> Enum.filter(& &1.requests)
    |> Enum.reject(&Insights.check_in?/1)
    |> Insights.phases()
    |> Enum.flat_map(&Insights.fold_repeats(&1.turns))
  end

  defp count_elements(view, selector) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.count()
  end

  describe "the replay as the way in" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "a session with several agents opens on its replay", %{conn: conn, session_id: id} do
      assert length(SessionAgents.roster(id)) > 1

      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}")

      assert has_element?(view, ~s(#tab-replay[aria-selected="true"]))
      assert has_element?(view, "#session-replay")
    end

    test "a view in the address is honoured over the default", %{conn: conn, session_id: id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}?view=tree")

      assert has_element?(view, ~s(#tab-tree[aria-selected="true"]))
      refute has_element?(view, "#session-replay")
    end

    test "the shared tail does not repeat under the replay", %{conn: conn, session_id: id} do
      {:ok, replay, _html} = live(conn, ~p"/sessions/#{id}?view=replay")

      for tail <- ~w(#session-requests #session-composition-panel #tool-calls-panel),
          do: refute(has_element?(replay, tail), "#{tail} repeated under the replay")

      assert has_element?(replay, "#session-requests-link")

      {:ok, tree, _html} = live(conn, ~p"/sessions/#{id}?view=tree")
      assert has_element?(tree, "#session-requests")
      assert has_element?(tree, "#tool-calls-panel")
    end

    test "a moment in the address is sent with the payload, and a bad one is not", %{
      conn: conn,
      session_id: id
    } do
      [_main, child | _] = SessionAgents.roster(id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}?view=replay&t=12&agent=#{child.id}")
      assert_push_event(view, "replay_data", %{moment: %{t: 12, agent: agent}})
      assert agent == child.id

      {:ok, bad, _html} = live(conn, ~p"/sessions/#{id}?view=replay&t=soon&agent=nobody")
      assert_push_event(bad, "replay_data", %{moment: nil})

      {:ok, negative, _html} = live(conn, ~p"/sessions/#{id}?view=replay&t=-5")
      assert_push_event(negative, "replay_data", %{moment: nil})
    end

    test "every row of the payload is an exit through Drill", %{conn: conn, session_id: id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}?view=replay")
      assert_push_event(view, "replay_data", payload)

      assert payload.requests != []

      for row <- payload.requests do
        assert List.last(row) =~ ~r|^/requests/[0-9a-f-]{36}\?via=sessions$|
      end

      assert payload.turns != []

      for [_, _, _, _, _, _, _, turn_id, href | _coverage] <- payload.turns do
        assert href == Drill.to({:session, id, turn: turn_id}, %{via: :sessions})
      end
    end

    test "money: an agent's priced requests sum, an unpriced one is a dash, never zero", %{
      conn: conn,
      session_id: id
    } do
      [main, child | _] = SessionAgents.roster(id)

      from(r in "gateway_requests", where: type(r.derived_agent_id, Ecto.UUID) == ^main.id)
      |> Repo.update_all(set: [cost_usd: Decimal.new("0.25"), unpriced: false])

      from(r in "gateway_requests", where: type(r.derived_agent_id, Ecto.UUID) == ^child.id)
      |> Repo.update_all(set: [cost_usd: nil, unpriced: true])

      {:ok, view, _html} = live(conn, ~p"/sessions/#{id}?view=replay")
      assert_push_event(view, "replay_data", payload)

      [main_row, child_row | _] = payload.agents
      assert main_row.id == main.id and child_row.id == child.id

      # Requests are indexed into the agents; count each agent's.
      count = fn index -> Enum.count(payload.requests, &(hd(&1) == index)) end

      assert main_row.cost ==
               "$" <> Metric.usd(Decimal.mult(Decimal.new("0.25"), count.(0)))

      assert main_row.unpriced == 0

      assert child_row.cost == nil
      assert child_row.unpriced == count.(1)
      assert count.(1) > 0

      costs = for [0 | _] = row <- payload.requests, do: Enum.at(row, 13)
      assert Enum.all?(costs, &(&1 == 0.25))
      assert for([1 | _] = row <- payload.requests, do: Enum.at(row, 13)) |> Enum.all?(&is_nil/1)
    end
  end

  describe "the way in for a session with one agent" do
    test "a session with one agent keeps the flame graph", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{seeded_session()}")

      assert has_element?(view, ~s(#tab-tree[aria-selected="true"]))
    end
  end

  describe "one clock for the page" do
    test "the toggle is on every tab and dates the heading and the slowest table", %{
      conn: conn
    } do
      session_id = seeded_session()
      session = Repo.get!(Session, session_id)

      {:ok, tree, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      assert has_element?(tree, "#clock-elapsed[aria-pressed='true']")

      # Elapsed has no origin in a heading, so it reads as clock time: the
      # shared localised form, whose server text is UTC and says so.
      started = IxwayWeb.TimeText.format(session.started_at, :second)
      assert has_element?(tree, ~s(#session-started time[data-local-time="second"]), started)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")
      [bar | _rest] = session_id |> Sessions.timeline() |> Waterfall.layout() |> elem(0)

      assert has_element?(
               view,
               grid_row("slowest-requests", bar.id),
               Waterfall.elapsed(bar.started_ms)
             )

      view |> element("#clock-local") |> render_click()

      # The same rows, so the grid keeps its element and sends its cells as data.
      assert grid_cell(view, "slowest-requests", bar.id, "started_ms") =~
               IxwayWeb.TimeText.format(bar.requested_at, :second)

      assert has_element?(view, ~s(#session-started time[data-local-time="second"]), started)
    end

    test "a timeline with nothing timed does not show zeros as measurements", %{conn: conn} do
      session_id = seeded_session()

      {:ok, view, _html} =
        live(conn, ~p"/sessions/#{session_id}?view=timeline&status=client_cancelled")

      assert has_element?(view, "#timeline-empty")
      refute has_element?(view, "#session-timeline-stats", "Wall clock")
      refute has_element?(view, "#session-timeline-stats", "Overcommit")
      refute has_element?(view, "#session-timeline-stats", "Peak in flight")
    end
  end

  # A turn no request served in time: the requests that carried its boundary
  # fall back to the boundary before it, which is what their threads say
  # without it — the stored serving turn is recorded per request (ADR-0144).
  defp unserve_last_turn!(path) do
    [previous, last] = Enum.take(path.turns, -2)

    Repo.update_all(
      from(r in "gateway_requests",
        where: r.serving_turn_id == type(^last.turn_id, :binary_id)
      ),
      set: [serving_turn_id: Ecto.UUID.dump!(previous.turn_id)]
    )
  end
end
