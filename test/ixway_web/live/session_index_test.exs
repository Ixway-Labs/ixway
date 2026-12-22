defmodule IxwayWeb.SessionIndexTest do
  @moduledoc """
  The sessions index against a moving ledger.

  Both of its tables were snapshots taken at mount: a conversation that started
  while the page was open never appeared, and a derived conversation — which
  by construction only exists *after* a background job runs — appeared only if
  you happened to reload after derivation finished, which is the case the page
  is least able to predict.

  The two halves are tested separately because they are fed by separate
  events, and the asserted table is tested for a property the naive fix would
  lose: it folds the tail payload arithmetically, so the `count(distinct …)`
  columns it cannot fold have to be restored by the reconcile rather than
  silently drifting.
  """

  # Not async: subscribes to the global digest topic, and drives the writer
  # that feeds it.
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Execution.Project
  alias Ixway.Gateway.Key
  alias Ixway.Observe
  alias Ixway.Observe.{Derive, Envelope, Identity, RequestRecord, Session, TailDigest}
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    Eligibility,
    LabeledSession,
    SessionInsight,
    TurnInsight,
    Worker,
    WorkProduct
  }

  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Repo
  alias Plug.Conn.Query, as: ConnQuery

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  defp tail_row(attrs) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        requested_at: DateTime.utc_now(),
        inserted_at: DateTime.utc_now(),
        requested_model: "claude-sonnet-4-5",
        resolved_model: "qwen3-32b",
        backend_id: "local-vllm",
        status: "ok",
        http_status: 200,
        stream: false,
        ttft_ms: 12,
        duration_ms: 340,
        input_tokens: 100,
        output_tokens: 20,
        cache_read_tokens: nil,
        cost_usd: "0.0100",
        unpriced: false,
        saving_usd: nil,
        baseline_unpriced: false,
        interrupted: false,
        session_id: "folded-session",
        request_class: "main"
      },
      attrs
    )
  end

  # The page consumes coalesced digests, not raw tail events — shaped by
  # `TailDigest.digest/2` so a hand-built message cannot drift from what the
  # server publishes. The send queues the message; `:sys.get_state/1` waits
  # for the view to have handled it.
  defp settle(view, attrs) do
    send(view.pid, {:tail_digest, TailDigest.digest([{:row, tail_row(attrs)}])})
    _ = :sys.get_state(view.pid)
    :ok
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp row_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#sessions-table tbody tr")
    |> LazyHTML.attribute("id")
  end

  defp row_count(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.count()
  end

  # `Sessions.overview/1` bounds its aggregate to the last seven days, so
  # fixture timestamps must be *recent*. The fixed date this replaced aged
  # out of that window a week after it was written and took fourteen tests
  # with it — green in CI on Saturday, red everywhere on Sunday.
  defp recent(offset_seconds \\ 0) do
    DateTime.utc_now()
    |> DateTime.add(-1, :hour)
    |> DateTime.add(offset_seconds, :second)
  end

  defp emit(session_id, model, requested_at) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1, :second),
      first_byte_at: DateTime.add(requested_at, 500, :millisecond),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      # Capped above a one-shot, so it classifies as a conversation turn: a
      # bare body with no tools and no cap is a probe, and the page's default
      # chip would hide its session.
      request_body: ~s({"model":"#{model}","max_tokens":4096,"messages":[]}),
      response_body:
        ~s({"id":"msg_1","model":"#{model}","role":"assistant","stop_reason":"end_turn",) <>
          ~s("content":[{"type":"text","text":"hello"}],) <>
          ~s("usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: model,
      resolved_model: model,
      backend_id: "session-backend",
      egress_path: :passthrough
    })

    Observe.sync()

    # The writer's tail broadcast is now sitting in the application's
    # TailDigest. Flushing delivers it to any mounted view immediately —
    # instead of on the coalescing timer, mid-assertion — and drains it
    # harmlessly when no view is up yet, so a digest of seed traffic cannot
    # arrive later and double-fold rows a mount query already counted.
    TailDigest.flush()
  end

  describe "asserted sessions" do
    test "a conversation that did not exist at mount appears when its first request settles",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      refute has_element?(view, "#sessions-table")

      settle(view, %{session_id: "brand-new"})

      assert has_element?(view, "#pending-brand-new")
      assert has_element?(view, "#pending-brand-new-requests", "1")
      assert has_element?(view, "#pending-brand-new-tokens", "100")

      # ADR-0064: the unpriced badge is a count of requests; the ledger
      # narrowed to this conversation and to unpriced lists them.
      settle(view, %{session_id: "brand-new", unpriced: true, cost_usd: nil})

      assert has_element?(
               view,
               ~s(#pending-brand-new-unpriced[href="/requests?cost=unpriced&session_id=brand-new&via=sessions&window=all"]),
               "+1"
             )

      assert has_element?(view, "#pending-brand-new-cost", "$0.01")
    end

    test "a second request folds into the row rather than adding one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: "folded", input_tokens: 100, output_tokens: 20})
      settle(view, %{session_id: "folded", input_tokens: 300, output_tokens: 5})

      assert row_count(view, "#sessions-table tbody tr") == 1
      assert has_element?(view, "#pending-folded-requests", "2")
      # 100 + 300 in, 20 + 5 out; 0.0100 + 0.0100 spent, read to the cent.
      assert has_element?(view, "#pending-folded-tokens", "400")
      assert has_element?(view, "#pending-folded-tokens", "25")
      assert has_element?(view, "#pending-folded-cost", "$0.02")
    end

    test "a row that states its total input folds that, not the raw meter", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: "cached", input_tokens: 20, total_input_tokens: 320})
      settle(view, %{session_id: "cached", input_tokens: 100, total_input_tokens: 100})

      assert has_element?(view, "#pending-cached-tokens", "420")
    end

    test "the most recently active conversation sorts to the top", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: "older"})
      settle(view, %{session_id: "newer"})
      settle(view, %{session_id: "older"})

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#sessions-table tbody tr")
        |> LazyHTML.attribute("id")

      assert ids == ["pending-older", "pending-newer"]
    end

    test "a request that asserted no session id contributes no row", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: nil})

      # `Sessions.overview/1` drops these; folding them in memory would invent
      # a conversation the query never returns — and `nil == nil` would make
      # one anonymous row claim every unkeyed request, which is most of them.
      refute has_element?(view, "#sessions-table")
      assert assigns(view).sessions == []
    end

    test "the distinct-model count the fold cannot advance is restored by the reconcile",
         %{conn: conn} do
      emit("reconciled", "model-a", recent())

      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#pending-reconciled-requests", "1")
      assert has_element?(view, "#pending-reconciled-models", "1")

      # A real settlement, through the real writer, which broadcasts on the
      # tail as a side effect — this is the production path, not a synthetic
      # message.
      emit("reconciled", "model-b", recent(300))
      _ = :sys.get_state(view.pid)

      # Folded immediately from the payload...
      assert has_element?(view, "#pending-reconciled-requests", "2")
      # ...but `count(distinct resolved_model)` is not derivable from a count
      # plus one model name, so it is knowingly stale until the throttled
      # re-query lands.
      assert has_element?(view, "#pending-reconciled-models", "1")
      assert assigns(view).reconcile_pending, "a settled request did not arm a reconcile"

      send(view.pid, :reconcile)

      assert has_element?(view, "#pending-reconciled-models", "2")
      assert has_element?(view, "#pending-reconciled-requests", "2")
      refute assigns(view).reconcile_pending
    end
  end

  # A reconstructed conversation with a real request behind it, which is what
  # every derived session has: `Sessions.overview/1` counts requests rather
  # than trusting `Session.request_count`, so a bare row would not appear.
  defp derived_session(key, attributed) do
    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        asserted_key: key,
        source: "prefix_graph",
        started_at: DateTime.utc_now(),
        last_seen_at: DateTime.utc_now(),
        request_count: 1,
        tree_total_tokens: attributed
      })

    emit(key, "model-a", recent())

    Repo.update_all(
      from(r in RequestRecord, where: r.session_id == ^key),
      set: [derived_session_id: session.id]
    )

    session
  end

  describe "derived conversations" do
    test "a conversation derived after mount appears on its own topic", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      refute has_element?(view, "#sessions-table")

      session = derived_session("derived-key", 4242)

      # Nothing announced yet, so the page has no reason to look and does not.
      refute has_element?(view, "#session-#{session.id}")

      Phoenix.PubSub.broadcast(
        Ixway.PubSub,
        Derive.topic(),
        {:derived, %{request_id: Ecto.UUID.generate(), session_id: session.id}}
      )

      assert assigns(view).reconcile_pending, "a derivation announcement did not arm a reconcile"

      send(view.pid, :reconcile)

      # Counted from the requests themselves rather than read off
      # `Session.request_count`, so every column in the row comes from one
      # grouping and they cannot disagree.
      assert has_element?(view, "#session-#{session.id}-requests", "1")
      assert has_element?(view, "#session-#{session.id}-attributed", "4,242")
      refute assigns(view).reconcile_pending
    end

    test "settlements and derivations share one throttle, not two", %{conn: conn} do
      # When these were two tables they had a timer each, and a burst that
      # touched both armed both. One table means one re-query, however many
      # events of either kind arrive inside the window — which is the whole
      # point of the throttle: the query count is bounded by the window, not by
      # the traffic.
      {:ok, view, _html} = live(conn, ~p"/sessions")

      refute assigns(view).reconcile_pending

      settle(view, %{session_id: "tail-only"})
      assert assigns(view).reconcile_pending

      Phoenix.PubSub.broadcast(
        Ixway.PubSub,
        Derive.topic(),
        {:derived, %{request_id: Ecto.UUID.generate(), session_id: Ecto.UUID.generate()}}
      )

      _ = :sys.get_state(view.pid)

      # Still armed once. Draining it settles both kinds of staleness at once.
      assert assigns(view).reconcile_pending

      send(view.pid, :reconcile)
      refute assigns(view).reconcile_pending
    end

    test "off the newest-first first page nothing arms the re-query; coming back reads", %{
      conn: conn
    } do
      emit("zzz-seed", "model-a", recent())
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      settle(view, %{session_id: "tail-only"})
      refute assigns(view).reconcile_pending, "a hidden-from-view change armed the GROUP BY"

      session = derived_session("derived-while-away", 77)

      # Back to the default order (asserted_key sorts ascending first, a
      # second click flips it, a third returns to last activity).
      view |> element("#sort-sessions-asserted_key") |> render_click()
      view |> element("#sort-sessions-last_at") |> render_click()

      assert assigns(view).sort == {:last_at, :desc}
      assert has_element?(view, "#session-#{session.id}")
    end

    test "a derived row opens its graphs; a pending one can only list requests",
         %{conn: conn} do
      # The badge is not decoration: a pending row has no tree and no timeline,
      # so offering to open one would be a link to a page with nothing on it.
      session = derived_session("openable", 10)

      {:ok, view, _html} = live(conn, ~p"/sessions")

      # The key chip is the anchor, the row navigates, and the arrow says
      # it is an entity page (ADR-0064).
      href = "/sessions/#{session.id}?via=sessions"
      assert has_element?(view, ~s(#session-#{session.id} td:first-child a[href="#{href}"]))
      refute has_element?(view, ~s(#session-#{session.id}[phx-click]))
      assert has_element?(view, ~s(#session-#{session.id}-drill[href="#{href}"][data-row-link]))

      # Folded, not reconciled: this one has no derived row behind it and a
      # re-query would simply drop it again.
      settle(view, %{session_id: "never-derived"})

      assert has_element?(view, "#pending-never-derived")

      refute has_element?(view, ~s(#pending-never-derived a[href^="/sessions/"])),
             "a row with no tree offered to open one"

      # It offers the ledger narrowed to its key instead — a funnel, not an arrow.
      pending_href = "/requests?session_id=never-derived"
      assert has_element?(view, ~s(#pending-never-derived-drill[href="#{pending_href}"]))
      assert has_element?(view, ~s(#pending-never-derived-drill .hero-magnifying-glass))

      assert has_element?(
               view,
               ~s(#pending-never-derived td:first-child a[href="#{pending_href}"])
             )
    end
  end

  describe "the update cue" do
    test "the cells that move carry the hook that flashes them", %{conn: conn} do
      # The flash itself is JS and nothing here proves it runs. What this pins
      # is the half that breaks silently: a value cell that folds but was never
      # wired, so it changes under the reader with nothing marking the moment.
      emit("cued", "model-a", recent())

      {:ok, view, _html} = live(conn, ~p"/sessions")
      send(view.pid, :reconcile)

      # A row that has settled but not yet derived — the state every
      # conversation is in for its first seconds, and one whose counts fold.
      row = "#pending-cued"

      for cell <- ~w(requests models tokens attributed cost last-at) do
        assert has_element?(view, ~s(#{row}-#{cell}[phx-hook="ValuePulse"])),
               "the #{cell} cell folds but nothing marks it when it changes"
      end
    end
  end

  describe "sorting" do
    setup do
      emit("aaa-first", "model-a", recent())
      emit("zzz-last", "model-b", recent(300))
      :ok
    end

    # The session cell also carries a `pending` badge, so this reads the id
    # itself rather than everything in the column.
    defp session_keys(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#sessions-table tbody tr td:nth-child(1) .font-mono")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    test "opens on newest activity and reverses on a second click", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "th[aria-sort='descending'] > #sort-sessions-last_at")

      assert session_keys(view) == ["zzz-last", "aaa-first"],
             "the default is no longer newest-first"

      view |> element("#sort-sessions-last_at") |> render_click()

      assert session_keys(view) == ["aaa-first", "zzz-last"]
      assert has_element?(view, "th[aria-sort='ascending'] > #sort-sessions-last_at")
    end

    test "a name column opens ascending, and only it carries the arrow", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      assert session_keys(view) == ["aaa-first", "zzz-last"]
      assert has_element?(view, "th[aria-sort='ascending'] > #sort-sessions-asserted_key")
      assert has_element?(view, "th[aria-sort='none'] > #sort-sessions-last_at")
    end

    test "a settling request keeps its place rather than jumping to the top", %{conn: conn} do
      # The fold keeps the row *set* current; the render decides the order. A
      # request landing while the table is sorted by name must not reorder it.
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      settle(view, %{session_id: "aaa-first"})

      assert session_keys(view) == ["aaa-first", "zzz-last"],
             "a settlement reordered a table sorted by something else"
    end

    @tag :regression
    test "the reconcile leaves the reader's chosen sort alone", %{conn: conn} do
      # It used to reset the sort to the default. The reconcile fires a couple
      # of seconds after any traffic, so on a busy gateway a reader could sort
      # by cost and be snapped back to newest-first before they had finished
      # reading the column — which made the feature unusable exactly when it
      # was worth having.
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      send(view.pid, :reconcile)
      _ = :sys.get_state(view.pid)

      assert has_element?(view, "th[aria-sort='ascending'] > #sort-sessions-asserted_key")
      assert session_keys(view) == ["aaa-first", "zzz-last"]
    end
  end

  describe "pagination" do
    # Twenty-six rows: one past the twenty-five-row default, which is the
    # smallest corpus that has a second page at all.
    defp seed_sessions(count) do
      at = recent()

      for n <- 1..count do
        # Zero-padded so the lexical order of the key matches the numeric one,
        # which is what lets a sorted column be asserted as a plain list.
        emit("sess-#{String.pad_leading(to_string(n), 3, "0")}", "model-a", DateTime.add(at, n))
      end
    end

    test "a table under the threshold gets no pager at all", %{conn: conn} do
      seed_sessions(3)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#sessions-table")
      refute has_element?(view, "#sessions-pager")
    end

    test "past the threshold it pages, and says how much it is showing",
         %{conn: conn} do
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert row_count(view, "#sessions-table tbody tr") == 25
      assert has_element?(view, "#sessions-pager-range", "1–25 of 26")
      assert has_element?(view, "#sessions-pager-position", "Page 1 of 2")

      view |> element("#sessions-pager-next") |> render_click()

      assert row_count(view, "#sessions-table tbody tr") == 1
      assert has_element?(view, "#sessions-pager-range", "26–26 of 26")
    end

    test "a page size shows that many rows", %{conn: conn} do
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view
      |> element("#sessions-pager-size-form")
      |> render_change(%{"table" => "sessions", "per_page" => "50"})

      assert row_count(view, "#sessions-table tbody tr") == 26
      refute has_element?(view, "#sessions-pager-next:not([disabled])")
    end

    test "sorting orders the whole corpus, not the page in front of you",
         %{conn: conn} do
      # The failure this guards against renders identically: every page looks
      # correctly sorted, and only the rows that should have *moved between*
      # pages give it away. Ascending page one must be the twenty-five lowest
      # keys in the corpus, so `sess-026` has to leave the screen entirely.
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      keys = session_keys(view)
      assert length(keys) == 25
      assert keys == Enum.sort(keys)
      assert List.first(keys) == "sess-001"

      refute "sess-026" in keys,
             "the highest key survived an ascending sort, so only the page was sorted"

      view |> element("#sessions-pager-next") |> render_click()

      assert session_keys(view) == ["sess-026"]
    end

    test "sort and page are in the URL, so Back and reload land on the same rows",
         %{conn: conn} do
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sort-sessions-asserted_key") |> render_click()
      assert_patch(view, ~p"/sessions?dir=asc&sort=asserted_key")

      view |> element("#sessions-pager-next") |> render_click()
      assert_patch(view, ~p"/sessions?dir=asc&page=2&sort=asserted_key")

      {:ok, reloaded, _html} = live(conn, ~p"/sessions?dir=asc&page=2&sort=asserted_key")
      assert session_keys(reloaded) == ["sess-026"]
      assert has_element?(reloaded, "th[aria-sort='ascending'] > #sort-sessions-asserted_key")
      assert has_element?(reloaded, "#sessions-pager-position", "Page 2 of 2")
    end

    test "a sort or page the table does not offer reads as the default", %{conn: conn} do
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions?sort=nope&dir=sideways&page=-3&per_page=7")

      assert has_element?(view, "th[aria-sort='descending'] > #sort-sessions-last_at")
      assert has_element?(view, "#sessions-pager-position", "Page 1 of 2")
      refute has_element?(view, "[id^='filter-ignored']")
    end

    test "choosing a new column returns to the first page", %{conn: conn} do
      # Page 4 of "by cost" is not page 4 of "by name", and the rows a reader
      # just asked to see first are on page 1 of the order they chose.
      seed_sessions(26)
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#sessions-pager-next") |> render_click()
      assert has_element?(view, "#sessions-pager-position", "Page 2 of 2")

      view |> element("#sort-sessions-asserted_key") |> render_click()

      assert has_element?(view, "#sessions-pager-position", "Page 1 of 2")
    end
  end

  describe "extraction sessions" do
    setup do
      # Two conversations plus one the labeler opened for itself — the shape
      # the `self` backend produces, where labeler sessions can far outnumber
      # conversations.
      emit("conversation-a", "claude-opus-5", recent())
      emit("conversation-b", "claude-opus-5", recent(10))
      emit("labeler-loop", "qwen3.8:latest", recent(20))
      Observe.sync()

      Repo.update_all(
        from(r in "gateway_requests", where: r.session_id == "labeler-loop"),
        set: [request_class: "ixway_extraction"]
      )

      :ok
    end

    test "the list excludes them by default, and a visible chip says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#filter-chip-class-ixway_extraction", "Class ≠ Ixway extraction")
      assert has_element?(view, "#pending-conversation-a-requests")
      assert has_element?(view, "#pending-conversation-b-requests")
      refute has_element?(view, "#pending-labeler-loop-requests")
    end

    test "removing the chip brings them back, and the URL remembers", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#filter-chip-class-ixway_extraction-remove") |> render_click()
      path = assert_patch(view)

      # The default is off by explicit marker, not by absence — so it stays
      # off when the reader next changes a filter.
      assert URI.decode(path) =~ "not[class]"
      assert has_element?(view, "#pending-labeler-loop-requests")
      assert has_element?(view, "#pending-conversation-a-requests")
      refute has_element?(view, "#filter-chip-class-ixway_extraction")

      view |> form("#session-filters", %{"key" => [""]}) |> render_change()
      assert_patch(view)
      assert has_element?(view, "#pending-labeler-loop-requests")
    end

    # Dropped only when *nothing* in the session survives the filter: a
    # conversation that happens to contain one excluded request is still a
    # conversation, and hiding it would lose real work.
    test "a conversation containing one excluded request is not dropped", %{conn: conn} do
      emit("conversation-a", "qwen3.8:latest", recent(30))
      Observe.sync()

      Repo.update_all(
        from(r in "gateway_requests",
          where: r.session_id == "conversation-a" and r.resolved_model == "qwen3.8:latest"
        ),
        set: [request_class: "ixway_extraction"]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#pending-conversation-a-requests")
    end

    # The fold has to exclude what the query excludes, or a reader watches the
    # difference: every labeler call minted a fresh session, the fold put it at
    # the top of the default sort, and the reconcile deleted it two seconds
    # later. The table jumped under the cursor for the whole of a backfill.
    test "a settling extraction request is never folded into the list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: "labeler-loop", request_class: "ixway_extraction"})

      refute has_element?(view, "#pending-labeler-loop-requests")
    end

    test "and is folded once the reader asks to see extraction", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#filter-chip-class-ixway_extraction-remove") |> render_click()
      assert_patch(view)
      settle(view, %{session_id: "labeler-loop", request_class: "ixway_extraction"})

      assert has_element?(view, "#pending-labeler-loop-requests")
    end

    # A peer on an older build broadcasts no class at all. Unknown must read
    # as "not extraction" — showing a spurious row during a rolling deploy is
    # recoverable; silently hiding a real conversation is not.
    test "a broadcast with no class at all is still folded", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      send(
        view.pid,
        {:tail_digest,
         TailDigest.digest([
           {:row, tail_row(%{session_id: "older-peer"}) |> Map.delete(:request_class)}
         ])}
      )

      _state = :sys.get_state(view.pid)

      assert has_element?(view, "#pending-older-peer-requests")
    end
  end

  # Housekeeping a harness sends under an id of its own: a title it names its
  # thread with, a check of a model's reasoning controls.
  defp housekeeping!(session_ids) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.session_id in ^session_ids),
      set: [request_class: "utility", request_subclass: "probe"]
    )
  end

  describe "housekeeping sessions" do
    setup do
      # One conversation, and the title thread and model checks its harness
      # sent beside it, each a session of its own.
      emit("conversation-a", "glm-5.3-flash", recent())
      emit("title-thread", "glm-5.3-flash", recent(10))
      emit("thinking-probe", "glm-5.3-flash", recent(11))
      housekeeping!(["title-thread", "thinking-probe"])
      :ok
    end

    test "the list hides them by default, and a visible chip says so", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(
               view,
               "#filter-chip-housekeeping_only-false",
               "Housekeeping only: false"
             )

      assert has_element?(view, "#pending-conversation-a-requests")
      refute has_element?(view, "#pending-title-thread-requests")
      refute has_element?(view, "#pending-thinking-probe-requests")
    end

    test "removing the chip brings them back, and the URL remembers", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#filter-chip-housekeeping_only-false-remove") |> render_click()
      path = assert_patch(view)

      assert URI.decode(path) =~ "not[housekeeping_only]="
      assert has_element?(view, "#pending-title-thread-requests")
      assert has_element?(view, "#pending-conversation-a-requests")

      view |> form("#session-filters", %{"key" => [""]}) |> render_change()
      assert_patch(view)
      assert has_element?(view, "#pending-thinking-probe-requests")
    end

    test "asking for housekeeping lists it alone", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?housekeeping_only=true")

      assert has_element?(view, "#filter-chip-housekeeping_only-true", "Housekeeping only: true")
      assert has_element?(view, "#pending-title-thread-requests")
      refute has_element?(view, "#pending-conversation-a-requests")
    end

    # The clause is the session's, not the request's: `not[class]=utility`
    # would also have stripped the conversation's own housekeeping out of
    # its counts.
    test "a conversation keeps the housekeeping derived into it", %{conn: conn} do
      session = derived_session("conversation-b", 10)
      emit("conversation-b", "glm-5.3-flash", recent(30))
      housekeeping!(["conversation-b"])

      Repo.update_all(
        from(r in RequestRecord, where: r.session_id == "conversation-b"),
        set: [derived_session_id: session.id]
      )

      # One of the two goes back to being the conversation's turn.
      Repo.update_all(
        from(r in RequestRecord,
          where: r.session_id == "conversation-b" and r.resolved_model == "model-a"
        ),
        set: [request_class: "main"]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#session-#{session.id}-requests", "2")
    end

    test "a housekeeping request that settles alone never opens a row", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      settle(view, %{session_id: "late-title", request_class: "utility"})

      refute has_element?(view, "#pending-late-title")
    end

    test "but folds into the conversation it was sent under", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")
      assert has_element?(view, "#pending-conversation-a-requests", "1")

      settle(view, %{session_id: "conversation-a", request_class: "utility"})

      assert has_element?(view, "#pending-conversation-a-requests", "2")
    end

    test "and opens a row once the reader asks to see housekeeping", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> element("#filter-chip-housekeeping_only-false-remove") |> render_click()
      assert_patch(view)
      settle(view, %{session_id: "late-title", request_class: "utility"})

      assert has_element?(view, "#pending-late-title")
    end

    test "under the inverse, a conversation's request opens nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?housekeeping_only=true")

      settle(view, %{session_id: "late-title", request_class: "utility"})
      settle(view, %{session_id: "late-title", request_class: "utility"})
      settle(view, %{session_id: "late-conversation", request_class: "main"})

      assert has_element?(view, "#pending-late-title-requests", "2")
      refute has_element?(view, "#pending-late-conversation")
    end
  end

  describe "the filter is the URL" do
    setup do
      emit("on-model-a", "model-a", recent())
      emit("on-model-b", "model-b", recent(10))
      emit("stale", "model-a", DateTime.add(DateTime.utc_now(), -3, :day))
      :ok
    end

    test "a model in the URL narrows the list and shows as a chip", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?model=model-b")

      assert has_element?(view, "#filter-chip-model-model-b", "Model: model-b")
      assert has_element?(view, "#pending-on-model-b")
      refute has_element?(view, "#pending-on-model-a")
    end

    test "the window narrows too, and the heading says which", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?window=day")

      assert has_element?(view, "p.page-scope", "24h")
      assert has_element?(view, "#pending-on-model-a")
      refute has_element?(view, "#pending-stale")

      {:ok, week, _html} = live(conn, ~p"/sessions")
      assert has_element?(week, "p.page-scope", "7d")
      assert has_element?(week, "#pending-stale")
    end

    test "a change in the bar patches the URL, and the reconcile keeps the narrowing", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      view |> form("#session-filters", %{"model" => ["model-b"]}) |> render_change()
      path = assert_patch(view)
      assert ConnQuery.decode(URI.parse(path).query)["model"] == ["model-b"]
      refute has_element?(view, "#pending-on-model-a")

      # A settlement on the other model arrives: not folded, and the re-query
      # it arms does not widen the page either.
      settle(view, %{session_id: "on-model-a", resolved_model: "model-a"})
      refute has_element?(view, "#pending-on-model-a")

      send(view.pid, :reconcile)
      refute has_element?(view, "#pending-on-model-a")
      assert has_element?(view, "#pending-on-model-b")
    end

    test "a new filter keeps the reader's sort and starts on page one", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?sort=asserted_key&dir=asc&page=2")

      view |> form("#session-filters", %{"model" => ["model-b"]}) |> render_change()
      path = assert_patch(view)

      assert ConnQuery.decode(URI.parse(path).query)["model"] == ["model-b"]
      assert path =~ "sort=asserted_key"
      assert path =~ "dir=asc"
      refute path =~ "page="
    end

    # A filter that matched nothing is not an empty gateway: onboarding copy
    # there sent a reader who had mistyped a filter off to reconfigure their
    # client.
    test "a filter that matches nothing says so, not the onboarding copy", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?model=no-such-model")

      assert has_element?(view, "#sessions-no-match", "No sessions match these filters")
      refute has_element?(view, "#sessions-empty")
      refute has_element?(view, "#sessions-no-match", "x-claude-code-session-id")
      assert has_element?(view, ~s(#sessions-no-match-clear[href="/sessions"]))
    end

    test "the columns that are product concepts say what they mean", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, ~s(#sort-sessions-agents[title*="subagent"]))
      assert has_element?(view, ~s(#sort-sessions-attributed[title*="counted once"]))
    end

    test "a dimension the page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions?colour=red&window=fortnight")

      assert has_element?(view, "#filter-invalid")
      assert has_element?(view, "#filter-ignored-colour", "ignored colour=red")
      assert has_element?(view, "#filter-ignored-window")
      assert has_element?(view, "#pending-on-model-a")
      assert has_element?(view, "#pending-on-model-b")
    end

    test "clear returns to the bare path and the default chip", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?model=model-b")

      refute has_element?(view, "#filter-clear[disabled]")
      view |> element("#filter-clear") |> render_click()

      assert_patch(view, ~p"/sessions")
      assert has_element?(view, "#filter-chip-class-ixway_extraction")
      assert has_element?(view, "#filter-clear[disabled]")
    end

    test "a known origin renders as one link back", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/sessions?via=insights&window=day")

      assert has_element?(view, ~s(#scope-via[href="/insights?window=day"]), "Purpose")
      # The browser repoints it at the address the reader left (return_links.js).
      assert has_element?(view, ~s(#scope-via[data-return-to="/insights"]))

      {:ok, unknown, _html} = live(conn, ~p"/sessions?via=https://evil.example")
      refute has_element?(unknown, "#scope-via")
    end
  end

  describe "the session purpose column" do
    setup do
      original = Application.get_env(:ixway, Ixway.Observe.Extract)

      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: Ixway.ExtractStubBackend,
        session_tier: true
      )

      on_exit(fn ->
        if original,
          do: Application.put_env(:ixway, Ixway.Observe.Extract, original),
          else: Application.delete_env(:ixway, Ixway.Observe.Extract)
      end)

      session_id = Ixway.TreeCorpus.seed_and_derive(store_content: true)

      for turn_id <- Eligibility.eligible_turn_ids(),
          do:
            :ok =
              Worker.perform(%Oban.Job{
                args: Extract.automatic_args(%{"turn_id" => turn_id})
              })

      # The corpus's timestamps are fixed and older than the seven-day window
      # the list reads; one constant shift moves it to "just now" without
      # reordering anything derived from it.
      delta = DateTime.diff(DateTime.utc_now(), ~U[2026-08-03 20:00:00.000000Z], :second) - 3600

      Repo.update_all(
        from(r in "gateway_requests",
          update: [
            set: [requested_at: fragment("? + make_interval(secs => ?)", r.requested_at, ^delta)]
          ]
        ),
        []
      )

      Repo.update_all(
        from(s in Session, where: s.id == type(^session_id, Ecto.UUID)),
        set: [
          last_seen_at: DateTime.add(DateTime.utc_now(), -(Identity.idle_boundary_seconds() + 60))
        ]
      )

      %{session_id: session_id}
    end

    # The turn-grain dimensions are EXISTS over the session's own rows: a
    # session appears when one of its turns qualifies, and a negated one
    # when none does.
    test "a turn's label, keyword and tool narrow the list, and their negations invert it", %{
      conn: conn,
      session_id: session_id
    } do
      row = "#session-#{session_id}"

      for {query, shown?} <- [
            {"activity=fix", true},
            {"activity=implement", false},
            {"not[activity]=fix", false},
            {"not[activity]=implement", true},
            {"domain=software", true},
            {"keyword=login", true},
            {"keyword=~lak", true},
            {"keyword=nowhere", false},
            {"tool=Bash", true},
            {"tool=NoSuchTool", false},
            {"not[tool]=NoSuchTool", true},
            {"kind=commit", false}
          ] do
        {:ok, view, _html} = live(conn, "/sessions?" <> query)

        assert has_element?(view, row) == shown?,
               "#{query}: expected the session #{if shown?, do: "shown", else: "hidden"}"

        refute has_element?(view, "#filter-invalid"), "#{query} was not applied"
      end
    end

    test "a work product's kind reaches the session through the label's anchor", %{
      conn: conn,
      session_id: session_id
    } do
      insight = Repo.one!(from ti in TurnInsight, limit: 1)

      Repo.insert!(%WorkProduct{
        turn_insight_id: insight.id,
        kind: "commit",
        title: "fix: the flaky login test",
        source: "deterministic"
      })

      {:ok, view, _html} = live(conn, ~p"/sessions?kind=commit")
      assert has_element?(view, "#session-#{session_id}")
      assert has_element?(view, "#filter-chip-kind-commit", "Product kind: Commit")

      {:ok, view, _html} = live(conn, ~p"/sessions?kind=pull_request")
      refute has_element?(view, "#session-#{session_id}")
    end

    # A list of opaque ids is unscannable; the purpose is the only thing on
    # the row that says which session is which.
    test "a summarized session carries its purpose, truncated and titled in full", %{
      conn: conn,
      session_id: session_id
    } do
      :ok =
        Worker.perform(%Oban.Job{
          args: Extract.automatic_args(%{"session_id" => session_id})
        })

      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, "#session-#{session_id}-purpose", "flaky login test")
      assert has_element?(view, ~s(#session-#{session_id}-purpose[title]))
    end

    test "an unsummarized session simply has no purpose line", %{conn: conn, session_id: sid} do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      refute has_element?(view, "#session-#{sid}-purpose")
    end
  end

  describe "the user column" do
    setup %{user: viewer} do
      on_exit(fn -> {:ok, _} = Settings.reset("insights.individual_level", nil, "test") end)

      owner =
        Ixway.AccountsFixtures.user_fixture(%{
          email: "key-owner-#{System.unique_integer()}@example.com"
        })

      key =
        Repo.insert!(%Key{
          name: "user-column-#{System.unique_integer([:positive])}",
          key_hash: :crypto.strong_rand_bytes(32),
          custody_kind: "personal",
          owner_user_id: owner.id,
          project_id: Project.default_id()
        })

      emit("owned", "model-a", recent())
      emit("keyless", "model-a", recent(1))

      Repo.update_all(
        from(r in RequestRecord, where: r.session_id == "owned"),
        set: [virtual_key_id: key.id]
      )

      %{owner: owner, viewer: viewer}
    end

    test "names the personal key's owner, and a muted dash where nobody owns the key", %{
      conn: conn,
      owner: owner
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      assert has_element?(view, ~s(#sort-sessions-users[title*="personal key"]))
      assert has_element?(view, "#pending-owned-users", owner.email)
      assert has_element?(view, "#pending-keyless-users .text-base-content\\/30", "—")
      refute has_element?(view, "#pending-keyless-users", "@")
    end

    test "sorts by name with sessions that have none last, whichever way it runs", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions")

      # Newest first opens with the keyless one on top.
      assert row_ids(view) == ["pending-keyless", "pending-owned"]

      view |> element("#sort-sessions-users") |> render_click()
      assert row_ids(view) == ["pending-owned", "pending-keyless"]

      view |> element("#sort-sessions-users") |> render_click()
      assert row_ids(view) == ["pending-owned", "pending-keyless"]
    end

    test "is withheld, never loaded, when individual people are off", %{
      conn: conn,
      owner: owner
    } do
      {:ok, _} = Settings.put("insights.individual_level", false)

      {:ok, view, html} = live(conn, ~p"/sessions")

      assert has_element?(view, ~s(#pending-owned-users [title*="individual level is off"]))
      refute html =~ owner.email
      refute render(view) =~ owner.email
      assert Enum.all?(assigns(view).sessions, &is_nil(&1.users))
    end

    test "Personal has no user column: every row there is the viewer's", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/me/sessions")

      refute has_element?(view, "#sort-sessions-users")
    end
  end

  describe "the attributed Person column" do
    setup do
      for setting <-
            ~w(insights.individual_level insights.min_group_size insights.individual_narratives) do
        on_exit(fn -> {:ok, _} = Settings.reset(setting, nil, "test") end)
      end

      {:ok, person} =
        Org.create_principal(%{kind: "human", display_name: "Attributed Person"})

      {:ok, _} =
        Org.claim_identity(%{
          principal_id: person.id,
          kind: "asserted_user",
          value: "session-person"
        })

      owner = Ixway.AccountsFixtures.user_fixture()

      for custody <- ["personal", "service"] do
        key =
          Repo.insert!(%Key{
            name: "person-#{custody}",
            key_hash: :crypto.strong_rand_bytes(32),
            custody_kind: custody,
            owner_user_id: if(custody == "personal", do: owner.id),
            service_custodian_user_id: if(custody == "service", do: owner.id),
            project_id: Project.default_id()
          })

        emit(custody, "model-a", recent())

        Repo.update_all(from(r in RequestRecord, where: r.session_id == ^custody),
          set: [virtual_key_id: key.id, asserted_user: "session-person"]
        )
      end

      emit("unattributed-person", "model-a", recent(1))
      %{person: person, owner: owner}
    end

    test "links claim attribution through either key custody while User stays custody-only", %{
      conn: conn,
      person: person,
      owner: owner
    } do
      {:ok, view, _} = live(conn, ~p"/sessions")

      for custody <- ["personal", "service"] do
        assert has_element?(
                 view,
                 ~s(#pending-#{custody}-people a[href*="principal=#{person.id}"]),
                 person.display_name
               )
      end

      assert has_element?(view, "#pending-personal-users", owner.email)
      assert has_element?(view, "#pending-service-users", "—")

      assert has_element?(
               view,
               "#pending-unattributed-person-people .text-base-content\\/30",
               "—"
             )

      view |> element("#sort-sessions-people") |> render_click()
      assert List.last(row_ids(view)) == "pending-unattributed-person"
    end

    test "the Person picker filters attributed sessions through either key custody and survives reload",
         %{
           conn: conn,
           person: person,
           owner: owner
         } do
      {:ok, other} = Org.create_principal(%{kind: "human", display_name: "Other Person"})

      {:ok, _} =
        Org.claim_identity(%{
          principal_id: other.id,
          kind: "asserted_user",
          value: "other-person"
        })

      emit("other-person", "model-a", recent(2))

      Repo.update_all(from(r in RequestRecord, where: r.session_id == "other-person"),
        set: [asserted_user: "other-person"]
      )

      # Exercise both overview branches through the actual picker, not only a URL.
      session =
        Repo.insert!(%Session{
          id: Ecto.UUID.generate(),
          asserted_key: "personal",
          source: "prefix_graph",
          started_at: recent(),
          last_seen_at: recent(),
          request_count: 1
        })

      Repo.update_all(from(r in RequestRecord, where: r.session_id == "personal"),
        set: [derived_session_id: session.id]
      )

      {:ok, view, _} = live(conn, ~p"/sessions")
      assert length(row_ids(view)) == 4
      view |> form("#session-filters", %{"principal" => [person.id]}) |> render_change()
      path = assert_patch(view)
      assert ConnQuery.decode(URI.parse(path).query)["principal"] == [person.id]
      assert has_element?(view, "#filter-chip-principal-#{person.id}", person.display_name)
      assert Enum.sort(row_ids(view)) == Enum.sort(["session-#{session.id}", "pending-service"])
      assert has_element?(view, "#session-#{session.id}-users", owner.email)
      assert has_element?(view, "#pending-service-users", "—")

      send(view.pid, :reconcile)
      assert Enum.sort(row_ids(view)) == Enum.sort(["session-#{session.id}", "pending-service"])
      {:ok, reloaded, _} = live(conn, path)

      assert Enum.sort(row_ids(reloaded)) ==
               Enum.sort(["session-#{session.id}", "pending-service"])

      reloaded |> form("#session-filters", %{"principal" => [other.id]}) |> render_change()
      assert_patch(reloaded)
      assert row_ids(reloaded) == ["pending-other-person"]

      reloaded
      |> form("#session-filters", %{"principal" => [Org.unattributed_value()]})
      |> render_change()

      assert_patch(reloaded)
      assert row_ids(reloaded) == ["pending-unattributed-person"]
      reloaded |> form("#session-filters", %{"principal" => [""]}) |> render_change()
      assert_patch(reloaded)
      assert length(row_ids(reloaded)) == 4
    end

    test "does not load names when individual disclosure is off or the floor exceeds one", %{
      conn: conn,
      person: person
    } do
      for {setting, value} <- [
            {"insights.individual_level", false},
            {"insights.min_group_size", 2}
          ] do
        {:ok, _} = Settings.put(setting, value)
        {:ok, view, _} = live(conn, ~p"/sessions")
        refute has_element?(view, "#sessions-table a", person.display_name)
        assert Enum.all?(assigns(view).sessions, &is_nil(&1.people))
        {:ok, _} = Settings.reset(setting, nil, "test")
      end
    end

    test "purpose beside an attributed person follows the narratives gate", %{conn: conn} do
      session =
        Repo.insert!(%Session{
          id: Ecto.UUID.generate(),
          asserted_key: "service",
          source: "prefix_graph",
          started_at: DateTime.utc_now(),
          last_seen_at: DateTime.utc_now(),
          request_count: 1
        })

      Repo.update_all(from(r in RequestRecord, where: r.session_id == "service"),
        set: [derived_session_id: session.id]
      )

      insight =
        %SessionInsight{}
        |> SessionInsight.changeset(%{
          session_key_hash: :crypto.strong_rand_bytes(32),
          purpose: "A private session purpose",
          model_id: "fixture",
          backend_id: "fixture",
          digest_version: "v1"
        })
        |> Repo.insert!()

      Repo.insert!(%LabeledSession{
        session_id: session.id,
        session_insight_id: insight.id
      })

      {:ok, _} = Settings.put("insights.individual_narratives", false)
      {:ok, view, _} = live(conn, ~p"/sessions")
      assert has_element?(view, "#session-#{session.id}-people", "Attributed Person")
      refute has_element?(view, "#session-#{session.id}-purpose")
      assert Enum.find(assigns(view).sessions, &(&1.id == session.id)).purpose == nil
      # The row says the purpose exists and was withheld, and the page says
      # why once — the organization's setting, not the viewer's role.
      assert has_element?(view, "#session-#{session.id}-purpose-withheld", "purpose withheld")
      assert has_element?(view, "#sessions-purpose-withheld", "Show narratives on person pages")
      assert has_element?(view, "#sessions-purpose-withheld", "not a permission of a role")
      refute render(view) =~ "A private session purpose"

      {:ok, _} = Settings.put("insights.individual_narratives", true)
      {:ok, view, _} = live(conn, ~p"/sessions")
      assert has_element?(view, "#session-#{session.id}-purpose", "A private session purpose")
      refute has_element?(view, "#session-#{session.id}-purpose-withheld")
      refute has_element?(view, "#sessions-purpose-withheld")
    end

    test "Personal has no Person column", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/me/sessions")
      refute has_element?(view, "#sort-sessions-people")
    end
  end

  test "an empty ledger says a session needs no header", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sessions")

    assert has_element?(view, "#sessions-empty", "No sessions in the last seven days")
    assert has_element?(view, "#sessions-empty", "no header is needed")
    refute has_element?(view, "#sessions-empty", "x-claude-code-session-id")
    refute has_element?(view, "#sessions-no-match")
  end
end
