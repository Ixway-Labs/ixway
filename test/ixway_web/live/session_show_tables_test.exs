defmodule IxwayWeb.SessionShowTablesTest do
  @moduledoc "Filtering, sorting, pagination, billed totals and composition."

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import IxwayWeb.DashboardMetrics, only: [delimit: 1]
  import IxwayWeb.SessionShowFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.{Billed, Ledger, RequestRecord, Sessions, Tree}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias IxwayWeb.{Drill, GridHelpers}
  alias Plug.Conn.Query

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

  # The filters were extracted so the two pages cannot disagree about what a
  # filter means. What is asserted here is the half unique to this page: the
  # filter scopes the tree, the timeline and the table together, and the tree
  # says out loud that it is no longer the session's total when it does.
  describe "filters" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "an unfiltered page shows placed attribution and lists every request",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      refute has_element?(view, "#session-filter-scope")
      assert has_element?(view, "#session-requests-table")

      assert has_element?(
               view,
               ~s(.flame-frame[data-name="placed attribution"] > rect[phx-value-key="0000"])
             )
    end

    test "a filter that matches nothing empties the table and the tree with it",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=gateway_error")

      assert has_element?(view, "#session-filter-scope")
      assert has_element?(view, "#session-requests-empty")

      # The tree is recomputed, so it is the *matching* requests' tree: none.
      # Its shape survives — the thread is still the thread — but every frame
      # claims nothing, which is exactly how an unattributed block draws.
      assert render(view) =~ "recomputed"
    end

    test "a filter narrows the table, and the tree is recomputed to agree",
         %{conn: conn, session_id: session_id} do
      total = Sessions.request_count(session_id)

      backend =
        Ledger.recent(derived_session_id: session_id, limit: 1) |> hd() |> Map.get(:backend_id)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=ok")

      # Not vacuous: the corpus has to have both matching and non-matching rows
      # for "narrows" to mean anything.
      matching = Ledger.recent(derived_session_id: session_id, status: "ok", limit: 500)
      assert matching != []
      assert length(matching) < total

      assert has_element?(view, "#session-filter-scope", "#{length(matching)} of #{total}")

      # The recomputed root still conserves — over the smaller pool.
      computed = Tree.compute(session_id, request_ids: Enum.map(matching, & &1.id))
      root = Enum.find(computed, &(&1.sort_key == "0000"))

      assert root.total_tokens > 0
      assert root.total_tokens <= Sessions.reconciliation(session_id).attributed

      # And a backend the corpus never used selects nothing at all.
      {:ok, none, _html} =
        live(conn, ~p"/sessions/#{session_id}?#{[view: "tree", backend_id: ["#{backend}-nope"]]}")

      assert has_element?(none, "#session-requests-empty")
    end

    test "the filter survives a tab switch and stays in the URL",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=ok")

      assert has_element?(view, "#session-filter-scope")

      view |> element("#tab-timeline") |> render_click()

      assert has_element?(view, "#waterfall")

      assert has_element?(view, "#session-filter-scope"),
             "switching tabs dropped the filter the reader had applied"
    end

    test "clearing puts every request back", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=gateway_error")
      assert has_element?(view, "#session-requests-empty")

      view |> element("#session-filter-clear") |> render_click()

      refute has_element?(view, "#session-filter-scope")
      refute has_element?(view, "#session-requests-empty")
    end
  end

  # The session's request table filters on `/requests`' own bar and URL
  # codec: the controls read the same, what is applied is a removable chip,
  # and a drill to `/requests` lands on the same rows under the same params.
  describe "the shared filter bar" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "draws /requests' controls, with values in prose", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      option = ~s(#session-filter-status option[value="gateway_error"])
      assert has_element?(view, option, "Gateway error")
      refute has_element?(view, option, "gateway_error")

      assert has_element?(view, "#session-filter-class[multiple]")
      assert has_element?(view, "#session-filter-cost")
      refute has_element?(view, "#session-filter-cost-min")

      # The path's own id is the page's param, not a filter this page
      # failed to apply — and with nothing applied there are no chips.
      refute has_element?(view, "#filter-invalid")
      refute has_element?(view, "#session-filter-chips")
    end

    test "an applied filter is a removable chip that keeps the tab", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline&status=ok")

      assert has_element?(view, "#session-filter-chips #filter-chip-status-ok", "Status: OK")

      view |> element("#filter-chip-status-ok-remove") |> render_click()

      assert_patch(view, ~p"/sessions/#{session_id}?via=sessions&view=timeline")
      refute has_element?(view, "#session-filter-scope")
      assert has_element?(view, "#tab-timeline[aria-selected='true']")
    end

    test "a change writes /requests' spelling into the URL and keeps the tab", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      view
      |> element("#session-request-filters")
      |> render_change(%{"backend" => ["alpha"], "_target" => ["backend"]})

      query = view |> assert_patch() |> URI.parse() |> Map.fetch!(:query) |> Query.decode()

      # `backend[]`, not this page's old `backend_id[]` — which still reads.
      assert query == %{"backend" => ["alpha"], "via" => "sessions", "view" => "billed"}
      assert has_element?(view, "#filter-chip-backend-alpha")
      assert has_element?(view, "#tab-billed[aria-selected='true']")
    end

    test "a class chip narrows the table to the matching requests", %{
      conn: conn,
      session_id: session_id
    } do
      rows = Ledger.recent(derived_session_id: session_id, limit: 500)
      assert length(rows) == Sessions.request_count(session_id)

      {class, members} =
        rows |> Enum.group_by(& &1.request_class) |> Enum.min_by(fn {_c, m} -> length(m) end)

      # Not vacuous: the chip has to leave some requests out.
      assert length(members) < length(rows)

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?#{[class: [class]]}")

      assert has_element?(view, "#filter-chip-class-#{class}")

      assert has_element?(
               view,
               "#session-filter-scope",
               "#{length(members)} of #{length(rows)} requests match"
             )

      for row <- rows -- members do
        refute has_element?(view, "#session-requests-table-row-#{row.id}")
      end
    end

    test "a window or a second session on a link is an ignored chip, not a silent slice", %{
      conn: conn,
      session_id: session_id
    } do
      # The corpus is dated in the past, so an hour that applied would empty
      # the table.
      assert Enum.all?(
               Ledger.recent(derived_session_id: session_id, limit: 500),
               &(DateTime.diff(DateTime.utc_now(), &1.requested_at) > 3600)
             )

      {:ok, view, _html} =
        live(conn, ~p"/sessions/#{session_id}?window=hour&session_id=somewhere-else")

      assert has_element?(view, "#filter-ignored-window", "window=hour")
      assert has_element?(view, "#filter-ignored-session_id", "session_id=somewhere-else")
      refute has_element?(view, "#session-requests-empty")
      refute has_element?(view, "#session-filter-scope")
    end

    test "Open in Requests lands on the same rows under the same params", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=ok")

      matching = Ledger.recent(derived_session_id: session_id, status: "ok", limit: 500)
      assert matching != []

      href =
        Drill.to(
          {:requests,
           Filter.new(:requests)
           |> Filter.put({:status, :eq, "ok"})
           |> Filter.put({:session, :eq, session_id})},
          %{window: :all, via: :sessions}
        )

      assert has_element?(view, ~s(a#session-requests-open[href="#{href}"]))
      assert has_element?(view, "#session-requests-open .hero-magnifying-glass")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#session-requests-open") |> render_click()

      {:ok, requests, _html} = live(conn, to)

      assert has_element?(requests, "#filter-chip-status-ok")
      assert has_element?(requests, "#filter-chip-session-#{session_id}")
      refute has_element?(requests, "#filter-invalid")

      # The same rows, newest first, as far as /requests' first page reaches.
      shown = Enum.take(matching, 25)
      assert row_count(requests, "#requests-rows > tr") == length(shown)

      for row <- shown do
        assert has_element?(requests, "#requests-#{row.id}")
      end
    end
  end

  describe "sorting" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    # One column of a DataTable's current page, as its cells read.
    defp column(view, table, key) do
      view |> GridHelpers.page_rows(table) |> Enum.map(&(&1 |> Map.fetch!(key) |> String.trim()))
    end

    defp header(table, key, sort),
      do: "##{table} [role=columnheader][data-key=#{key}][aria-sort=#{sort}]"

    test "largest frames opens biggest-first and reverses on a second click",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      biggest = column(view, "largest-frames", "self_tokens")
      assert length(biggest) > 1

      numbers = Enum.map(biggest, &(&1 |> String.replace(",", "") |> String.to_integer()))
      assert numbers == Enum.sort(numbers, :desc), "the default is no longer biggest-first"

      Masu.Test.sort(view, GridHelpers.grid_id(view, "largest-frames"), {"self_tokens", :asc})

      reversed =
        view
        |> column("largest-frames", "self_tokens")
        |> Enum.map(&(&1 |> String.replace(",", "") |> String.to_integer()))

      assert reversed == Enum.sort(reversed, :asc)

      # Reversing must not merely flip the rows that were on screen — the
      # smallest frame in the *session* has to arrive first.
      smallest =
        view |> assigns() |> Map.fetch!(:largest) |> Enum.map(& &1.self_tokens) |> Enum.min()

      assert List.first(reversed) == smallest,
             "reversing the sort only reordered the visible page"
    end

    test "a different column sorts by itself rather than reversing the old one",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      Masu.Test.sort(view, GridHelpers.grid_id(view, "largest-frames"), {"name", :asc})

      names = column(view, "largest-frames", "name")
      assert names == Enum.sort(names), "a name column should sort ascending"

      # And the order moved with it: the new column replaces the default.
      assert grid_sorts(view, "largest-frames") == [%{"key" => "name", "dir" => "asc"}]
    end

    test "slowest requests sorts on a derived column too", %{conn: conn, session_id: session_id} do
      # `generating` is total minus wait — it is computed for the sort rather
      # than stored, and a bar with no first byte has none of it.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#slowest-requests")
      assert has_element?(view, header("slowest-requests", "ms", "descending"))

      Masu.Test.sort(view, GridHelpers.grid_id(view, "slowest-requests"), {"generating", :desc})

      assert grid_sorts(view, "slowest-requests") == [%{"key" => "generating", "dir" => "desc"}]
      assert GridHelpers.page_rows(view, "slowest-requests") != []
    end

    test "request search and filters cover the admitted requests beyond page one",
         %{conn: conn, session_id: session_id} do
      [latest | rest] = Ledger.recent(derived_session_id: session_id)
      oldest = List.last(rest)

      Repo.update_all(from(r in RequestRecord, where: r.id == ^oldest.id),
        set: [requested_model: "model-on-later-page", first_byte_at: nil]
      )

      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      table = "session-requests-table"
      grid = GridHelpers.grid_id(view, table)

      assert grid_config(view, table)["pageSize"] == 5
      assert hd(Masu.Test.ids(view, grid, count: 5)) == latest.id
      refute oldest.id in Masu.Test.ids(view, grid, count: 5)
      Masu.Test.search(view, grid, "model-on-later-page")
      assert Masu.Test.ids(view, grid) == [oldest.id]

      Masu.Test.search(view, grid, "")
      refute has_element?(view, "##{table} [role=columnheader]", "TTFT")
      Masu.Test.layout(view, grid, hidden: [:input_tokens, :resolved_model, :backend_id])
      Masu.Test.filter(view, grid, [{:ttft_ms, :is_nil, nil}])
      assert Masu.Test.ids(view, grid) == [oldest.id]
      Masu.Test.filter(view, grid, [])

      for direction <- [:asc, :desc] do
        Masu.Test.sort(view, grid, {:ttft_ms, direction})
        assert List.last(Masu.Test.ids(view, grid, count: 100)) == oldest.id
      end
    end
  end

  describe "collapsing" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "the two detail tables start folded, open, and fold again", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#toggle-largest[aria-expanded='false']")

      # Hidden rather than unrendered: opening must not re-run the table.
      assert has_element?(view, ".hidden #largest-frames")

      view |> element("#toggle-largest") |> render_click()

      assert has_element?(view, "#toggle-largest[aria-expanded='true']")
      refute has_element?(view, ".hidden #largest-frames")

      view |> element("#toggle-largest") |> render_click()

      assert has_element?(view, "#toggle-largest[aria-expanded='false']")
      assert has_element?(view, ".hidden #largest-frames")
    end

    test "each panel folds on its own", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=timeline")

      assert has_element?(view, "#toggle-slowest[aria-expanded='false']")

      view |> element("#toggle-slowest") |> render_click()

      assert has_element?(view, "#toggle-slowest[aria-expanded='true']")

      view |> element("#tab-tree") |> render_click()

      # Opening one did not open the other, and switching tabs kept it open.
      assert has_element?(view, "#toggle-largest[aria-expanded='false']")
      assert has_element?(view, "#toggle-tools[aria-expanded='true']")
    end
  end

  describe "the billed view" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    # ADR-0064: the unpriced count is this session's unpriced requests, and
    # the ledger narrowed to both lists them.
    test "the heading's unpriced count opens this session's unpriced requests", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      href = "/requests?cost=unpriced&session=#{session_id}&via=sessions&window=all"
      assert has_element?(view, ~s(a#session-cost-unpriced[href="#{href}"]))
      # The count is stated once, in the heading: the Billed tab has no tile for it.
      refute has_element?(view, "#billed-unpriced")

      {:error, {:live_redirect, %{to: to}}} =
        view |> element("#session-cost-unpriced") |> render_click()

      {:ok, requests, _html} = live(conn, to)
      assert has_element?(requests, "#filter-chip-session-#{session_id}")
      assert has_element?(requests, "#filter-chip-unpriced-true", "Cost: true")
      assert has_element?(requests, "#requests-table tbody tr")
    end

    test "states the session cost once, in the heading", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      assert has_element?(view, "#session-cost")
      refute has_element?(view, "#billed-panel-cost")
      refute has_element?(view, "#billed-filtered-cost")
      refute has_element?(view, "#billed-unpriced")
      assert has_element?(view, "#billed-input.ix-stat-hero")
    end

    test "restates provider usage request by request", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      assert has_element?(view, "#billed-graph")
      assert has_element?(view, "#billed-panel")

      # Every corpus request seeds `unpriced: true`, so the cost is unknown —
      # the stat must say UNPRICED, never $0.00.
      assert has_element?(view, ".badge", "UNPRICED")
      refute view |> render() |> String.contains?("$0.00")

      # The stat strip names Input and Output separately, from the same
      # usage the graph draws; no single "billed" sum stands in for them.
      %{input: %{tokens: input}, output: %{tokens: output}} = Billed.summary(session_id)
      assert input > 0 and output > 0
      assert has_element?(view, "#billed-input .ix-label", "Input")
      assert has_element?(view, "#billed-input", IxwayWeb.Metric.display(input, :count).text)
      assert has_element?(view, ~s(#billed-input [data-tip="#{delimit(input)}"]))
      assert has_element?(view, "#billed-output .ix-label", "Output")
      assert has_element?(view, ~s(#billed-output [data-tip="#{delimit(output)}"]))
      refute has_element?(view, "#billed-tokens")
    end

    test "every request frame carries an anchor to its request", %{
      conn: conn,
      session_id: session_id
    } do
      # The billed graph draws one frame per request; the id was selected
      # by the query and dropped one function up, so the frame could be
      # zoomed but never opened. The label is the anchor; the zoom stays.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      requests =
        Repo.all(
          from r in Ixway.Observe.RequestRecord,
            where: r.derived_session_id == type(^session_id, :binary_id),
            order_by: [asc: r.requested_at],
            select: r.id
        )

      assert length(requests) > 1

      # Only frames wide enough to draw are in the DOM (the graph says how
      # many it hid), so the assertion runs over the request frames it drew:
      # every one of them carries the anchor to *its* request.
      drawn =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#billed-graph [id^="frame-0000."]))
        |> LazyHTML.attribute("id")
        |> Enum.filter(&Regex.match?(~r/\Aframe-0000\.\d{4}\z/, &1))

      assert length(drawn) > 1

      for "frame-0000." <> index <- drawn do
        id = Enum.at(requests, String.to_integer(index) - 1)

        assert has_element?(
                 view,
                 ~s(#billed-graph [id="frame-0000.#{index}"] a[href="/requests/#{id}?via=sessions"])
               )
      end

      # Leaves restate usage components and have no page.
      leaves =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#billed-graph [id^="frame-0000."]))
        |> LazyHTML.attribute("id")
        |> Enum.filter(&Regex.match?(~r/\Aframe-0000\.\d{4}\.\d{4}\z/, &1))

      assert leaves != []

      for leaf <- leaves do
        refute has_element?(view, ~s(#billed-graph [id="#{leaf}"] a))
      end
    end

    test "zooming into one request and back", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=billed")

      refute has_element?(view, "#billed-fit")

      render_click(view, "zoom", %{"key" => "0000.0001"})
      assert has_element?(view, "#billed-fit")

      view |> element("#billed-fit") |> render_click()
      refute has_element?(view, "#billed-fit")
    end
  end

  describe "the composition panel" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "states the budget and breaks the session's tokens into buckets", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      assert has_element?(view, "#session-composition")

      # The header restates the conservation pair: attributed total against
      # billed input, with the difference named as replay.
      %{attributed: attributed, billed: billed} = Sessions.reconciliation(session_id)
      assert has_element?(view, "#session-composition-budget", delimit(attributed))
      assert has_element?(view, "#session-composition-budget", delimit(billed))

      # The corpus carries tool definitions; the bucket row is there and it
      # opens into named components — through a button that says whether it
      # is open, so a keyboard or a screen reader can operate it.
      assert has_element?(view, "#session-composition-tool_defs")
      refute has_element?(view, ~s(tr[id^="session-composition-tool_defs-"]))

      toggle = "button#session-composition-toggle-tool_defs"
      assert has_element?(view, ~s(#{toggle}[aria-expanded="false"]))

      view
      |> element(toggle)
      |> render_click()

      assert has_element?(view, ~s(#{toggle}[aria-expanded="true"]))
      assert has_element?(view, ~s(tr[id^="session-composition-tool_defs-"]))

      # Each component links to its cross-session detail on /agents/composition.
      assert has_element?(
               view,
               ~s(tr[id^="session-composition-tool_defs-"] a[href^="/agents/composition?tool="])
             )

      # A second click folds it back.
      view
      |> element(toggle)
      |> render_click()

      refute has_element?(view, ~s(tr[id^="session-composition-tool_defs-"]))
    end

    test "MCP tools file under their server, which opens like a bucket", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      view |> element("#session-composition-toggle-tool_defs") |> render_click()

      # The corpus connects several MCP servers. Their definitions are one
      # row per server, not one per tool — the whole point of the grouping.
      server = "#session-composition-tool_defs-mcp-samplehub"
      server_toggle = "button#session-composition-toggle-tool_defs-mcp-samplehub"
      assert has_element?(view, server)
      assert has_element?(view, ~s(#{server_toggle}[aria-expanded="false"]))
      refute has_element?(view, ~s(tr[id^="#{String.trim_leading(server, "#")}-"]))

      view |> element(server_toggle) |> render_click()
      assert has_element?(view, ~s(#{server_toggle}[aria-expanded="true"]))

      # Opening the server yields its own tools, each addressed by its wire
      # name and scoped to this session rather than to the population.
      assert has_element?(view, ~s(tr[id^="#{String.trim_leading(server, "#")}-"]))

      assert has_element?(
               view,
               ~s|a[href^="/agents/composition?tool=mcp__samplehub__"][href*="session=#{session_id}"]|
             )

      view |> element(server_toggle) |> render_click()
      refute has_element?(view, ~s(tr[id^="#{String.trim_leading(server, "#")}-"]))
    end

    test "a component row states how much of it was measured", %{
      conn: conn,
      session_id: session_id
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      view |> element("#session-composition-toggle-tool_defs") |> render_click()

      # The bucket's own exactness was always rendered; its components' was a
      # blank cell, which reads as "no answer" rather than as an answer.
      server = "#session-composition-tool_defs-mcp-samplehub"
      assert has_element?(view, "#{server} td:last-child", ~r/\d+\.\d%/)

      view
      |> element("button#session-composition-toggle-tool_defs-mcp-samplehub")
      |> render_click()

      assert has_element?(
               view,
               ~s|tr[id^="session-composition-tool_defs-mcp-samplehub-"] td:last-child|,
               ~r/\d+\.\d%/
             )
    end

    test "the filter scopes it, exactly like the tree", %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree&status=ok")

      # Narrowed: the panel says so instead of quoting the whole session's
      # budget line.
      assert has_element?(view, "#session-composition-budget", "matching requests only")
    end
  end

  defp grid_page(view, table), do: grid_config(view, table)["page"]

  describe "pagination" do
    setup %{tree_snapshot: snapshot} do
      %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
    end

    test "the frames table lists every frame, a page at a time",
         %{conn: conn, session_id: session_id} do
      # This panel used to `Enum.take(12)`. A session with two hundred frames
      # showed twelve and said nothing about the rest, which reads as a
      # complete account of where the tokens went and is not one.
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")
      grid = GridHelpers.grid_id(view, "largest-frames")

      total = Masu.Test.total(view, grid)
      assert total > 12, "the corpus is too small to prove the truncation is gone"
      assert total == length(assigns(view).largest)

      assert grid_config(view, "largest-frames")["pageSize"] == 5
      assert row_count(view, "#largest-frames .masu-body .masu-row") == 5
      assert length(Masu.Test.ids(view, grid, count: 100)) == total
    end

    test "each table keeps its own page and page size",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      for table <- ~w(largest-frames tool-calls session-requests-table) do
        assert grid_config(view, table)["pageSize"] == 5
      end

      set_page_size(view, "session-requests-table", 10)
      Masu.Test.page(view, GridHelpers.grid_id(view, "largest-frames"), 2)

      assert grid_page(view, "largest-frames") == 1
      assert grid_page(view, "session-requests-table") == 0
      assert grid_config(view, "session-requests-table")["pageSize"] == 10
      assert grid_config(view, "tool-calls")["pageSize"] == 5
    end

    test "sorting the frames table keeps it on its first page",
         %{conn: conn, session_id: session_id} do
      {:ok, view, _html} = live(conn, ~p"/sessions/#{session_id}?view=tree")

      Masu.Test.sort(view, GridHelpers.grid_id(view, "largest-frames"), {"name", :asc})

      assert grid_page(view, "largest-frames") == 0
      assert grid_sorts(view, "largest-frames") == [%{"key" => "name", "dir" => "asc"}]
    end

    defp row_count(view, selector) do
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.count()
    end
  end
end
