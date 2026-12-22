defmodule IxwayWeb.OverviewLiveTest do
  @moduledoc """
  The overview page, which is now a renderer and a subscription.

  The folding, coalescing and reconciling moved to
  `Ixway.Observe.Overview` and are tested there. What is left here is what
  this module still owns: that it shows what the aggregator publishes, that
  mounting and switching windows cost no query, and that a late broadcast from
  a window the viewer has left cannot overwrite the one they are on.
  """

  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Overview}
  alias Ixway.Repo

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok = Overview.reconcile()
    :ok
  end

  test "the command palette searches on Overview although the page keeps spend slices as :keys",
       %{conn: conn} do
    {:ok, key, _token} = Keys.create_key(%{name: "palette-key"})
    {:ok, view, _html} = live(conn, ~p"/organization")
    broadcast(%{virtual_key_id: key.id, key_name: "palette-key"})

    # The page's `:keys` are its spend slices: rows with no `status`.
    assert eventually(fn ->
             match?([%{} | _], :sys.get_state(view.pid).socket.assigns[:keys])
           end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        view
        |> element("#platform-commands")
        |> render_hook("jumon:search", %{"v" => 1, "ref" => 1, "query" => "palette"})

        # The search runs off the LiveView process; give it time to fail.
        Process.sleep(500)
        render(view)
      end)

    refute log =~ "a search failed"
  end

  defp eventually(check, tries \\ 40) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(check, tries - 1)
    end
  end

  defp broadcast(overrides \\ %{}) do
    row =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          requested_at: DateTime.utc_now(),
          requested_model: "live-model",
          resolved_model: "live-model",
          backend_id: "live-backend",
          status: "ok",
          http_status: 200,
          stream: false,
          ttft_ms: 10,
          duration_ms: 20,
          input_tokens: 100,
          output_tokens: 10,
          cache_read_tokens: 40,
          cost_usd: "0.5",
          unpriced: false,
          saving_usd: "0.25",
          baseline_unpriced: false,
          interrupted: false,
          session_id: "live-session"
        },
        overrides
      )
      |> with_input()

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row})
  end

  # The writer's tail carries Input beside the raw meter: Anthropic-style
  # here, so Input is the raw input plus the cache reads. An override that
  # states `total_input_tokens` keeps it.
  defp with_input(%{input_tokens: nil} = row), do: Map.put_new(row, :total_input_tokens, nil)

  defp with_input(row) do
    row
    |> Map.put_new(:total_input_tokens, row.input_tokens + (row[:cache_read_tokens] || 0))
    |> Map.put_new(:uncached_input_tokens, row.input_tokens)
  end

  defp count_queries(fun) do
    parent = self()
    handler = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _e, _m, meta, _c -> send(parent, {:query, meta[:query], self()}) end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    drain([])
  end

  defp drain(acc) do
    receive do
      {:query, q, pid} -> drain([{q, pid} | acc])
    after
      50 -> acc
    end
  end

  describe "selected period spend share" do
    defp share_href(view, selector) do
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> List.first()
    end

    test "work drills retain request filters and residuals have no false target", %{conn: conn} do
      Ixway.WorkforceCorpus.seed()

      {:ok, view, _} =
        live(conn, ~p"/organization?window=day&backend=alpha&class=main&user=acct-ann")

      view |> element("#overview-share-work") |> render_click()
      render_async(view)

      assert has_element?(
               view,
               "#overview-share-rows a[href*='activity=implement'][href*='backend=alpha'][href*='class=main'][href*='user=acct-ann']"
             )

      refute has_element?(view, "#overview-share-rows a[href*='activity=unplaced']")
      refute has_element?(view, "#overview-share-rows a[href*='activity=overhead']")
    end

    test "period refresh keeps completed charts, and a population change clears them", %{
      conn: conn
    } do
      c = Ixway.WorkforceCorpus.seed()
      {:ok, view, _} = live(conn, ~p"/organization?window=day")

      view |> element("#overview-share-unit") |> render_click()
      render_async(view)
      drill = "#overview-share-rows a[href*='org_unit=#{c.engineering.id}']"

      render_patch(view, ~p"/organization?window=week")
      assert has_element?(view, "#overview-share[aria-busy=true] #overview-share-donut")
      assert has_element?(view, "#overview-trend[aria-busy=true] #overview-trend-chart")
      assert has_element?(view, "#overview-share header #overview-share-viz-show-table")
      assert share_href(view, drill) =~ "window=day"

      render_click(view, "refresh", %{section: "share"})
      render_async(view)
      assert share_href(view, drill) =~ "window=week"

      render_patch(view, ~p"/organization?window=week&backend=alpha")
      refute has_element?(view, "#overview-share-viz")
      refute has_element?(view, "#overview-trend-viz")
    end

    test "people and unit parts drill to the People view, not to raw requests", %{conn: conn} do
      c = Ixway.WorkforceCorpus.seed()
      {:ok, view, _} = live(conn, ~p"/organization?window=day")

      view |> element("#overview-share-people") |> render_click()
      render_async(view)

      href = share_href(view, "#overview-share-rows a[href*='principal=#{c.ann.id}']")
      assert href =~ "/workforce?"
      assert href =~ "principal=#{c.ann.id}"
      assert href =~ "window=day"
      assert href =~ "via=overview"
      refute href =~ "/requests"

      view |> element("#overview-share-unit") |> render_click()
      render_async(view)

      href = share_href(view, "#overview-share-rows a[href*='org_unit=#{c.engineering.id}']")
      assert href =~ "/workforce?"
      refute href =~ "/requests"

      view |> element("#overview-share-people") |> render_click()
      render_async(view)

      href = share_href(view, "#overview-share-unattributed-drill")
      assert href =~ "/workforce?"
      assert href =~ "principal=#{Ixway.Org.unattributed_value()}"
    end

    test "unattributed is a pinned muted line, out of the chart until included", %{conn: conn} do
      Ixway.WorkforceCorpus.seed()
      {:ok, view, _} = live(conn, ~p"/organization?window=day")

      view |> element("#overview-share-people") |> render_click()
      render_async(view)

      assert has_element?(view, "#overview-share-people", "Top people")
      refute has_element?(view, "#overview-share-rows", "Unattributed")
      refute has_element?(view, "#overview-share-donut", "Unattributed")
      assert has_element?(view, "#overview-share-unattributed", "Unattributed")
      assert has_element?(view, "#overview-share-unattributed", "2 requests")
      assert has_element?(view, "#overview-share-unattributed", "$0.20")

      view |> element("#overview-share-unattributed-toggle") |> render_click()
      assert has_element?(view, "#overview-share-donut", "Unattributed")
      assert has_element?(view, "#overview-share-unattributed-toggle[checked]")

      view |> element("#overview-share-unattributed-toggle") |> render_click()
      refute has_element?(view, "#overview-share-donut", "Unattributed")

      # Sorting the table cannot move it: it is not a row of the sorted table.
      grid = IxwayWeb.GridHelpers.grid_id(view, "overview-share-rows")
      Masu.Test.sort(view, grid, {"label", :asc})
      assert has_element?(view, "#overview-share-unattributed", "Unattributed")
    end

    test "switches between model, business unit, top people and work type", %{conn: conn} do
      c = Ixway.WorkforceCorpus.seed()
      previous = Application.fetch_env(:ixway, :demo_runtime)
      Application.put_env(:ixway, :demo_runtime, %{read_only: true})

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:ixway, :demo_runtime, value)
          :error -> Application.delete_env(:ixway, :demo_runtime)
        end
      end)

      {:ok, view, _} = live(conn, ~p"/organization?window=day")
      assert has_element?(view, "#overview-share-model[aria-pressed=true]")

      # One selector drives both panels; neither draws a selector of its own.
      assert has_element?(
               view,
               "#overview-spend-by[role=group].overflow-x-auto[aria-label='Spend breakdown']"
             )

      refute has_element?(view, "#overview-share [aria-label='Spend share breakdown']")
      refute has_element?(view, "#overview-trend-model")

      render_async(view)
      assert has_element?(view, "#overview-trend-chart [data-series]")
      assert has_element?(view, "#overview-trend-viz-show-table")

      for by <- ["unit", "model", "people", "work"] do
        view |> element("#overview-share-#{by}") |> render_click()
        render_async(view)
        assert has_element?(view, "#overview-share-#{by}[aria-pressed=true]")
        assert has_element?(view, "#overview-trend-chart [data-series]")
      end

      view |> element("#overview-share-unit") |> render_click()
      render_async(view)
      assert has_element?(view, "#overview-trend-chart [data-series='Engineering']")

      # The share and the trend wear one colour per part.
      doc = view |> render() |> LazyHTML.from_fragment()

      [donut_style] =
        doc
        |> LazyHTML.query("#overview-share-donut [data-slice='Engineering']")
        |> LazyHTML.attribute("style")

      [bar_style | _] =
        doc
        |> LazyHTML.query("#overview-trend-chart [data-series='Engineering']")
        |> LazyHTML.attribute("style")

      [_, hue] = Regex.run(~r/--flame-([a-z]+)-line/, donut_style)
      assert bar_style =~ "--flame-#{hue}-fill"

      assert has_element?(view, "#overview-trend-rows", "Engineering")
      view |> element("#overview-share-unit") |> render_click()
      render_async(view)
      assert has_element?(view, "#overview-share-rows", "Engineering")
      assert has_element?(view, "#overview-share-donut", "Engineering")
      view |> element("#overview-share-people") |> render_click()
      render_async(view)
      assert has_element?(view, "#overview-share-donut", "Ann")
      assert has_element?(view, "#overview-share-rows a[href*='principal=#{c.ann.id}']")
      view |> element("#overview-share-work") |> render_click()
      render_async(view)
      assert has_element?(view, "#overview-share-rows", "implement")
      assert has_element?(view, "#overview-share-rows a[href*='activity=implement']")
    end
  end

  describe "the token tile reads Input" do
    # Anthropic-style usage: the raw meter (12) excludes the 52,500 read from
    # and written to the cache, so a share of it would read 416,666.7%.
    defp settle_cached!(at) do
      Observe.emit(%Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: at,
        completed_at: at,
        status: :ok,
        http_status: 200,
        stream: false,
        session: %{
          id: "tile-#{System.unique_integer([:positive])}",
          agent_id: nil,
          parent: nil,
          source: "client_header"
        },
        request_body: ~s({"model":"tile-model","messages":[]}),
        requested_model: "tile-model",
        resolved_model: "tile-model",
        backend_id: "tile-backend",
        egress_path: :passthrough,
        usage_override: %{
          "input_tokens" => 12,
          "output_tokens" => 40,
          "cache_read_tokens" => 50_000,
          "cache_write_5m_tokens" => 2_000,
          "cache_write_1h_tokens" => 500,
          "input_includes_cached" => false
        }
      })

      Observe.sync()
    end

    test "total input, and a cache-read share of it that cannot pass 100%", %{conn: conn} do
      settle_cached!(DateTime.add(DateTime.utc_now(), -2 * 3600, :second))
      :ok = Overview.reconcile()

      {:ok, view, _html} = live(conn, ~p"/organization")

      assert has_element?(view, ~s(#overview-stats [data-tip="52,512"]))
      assert has_element?(view, "#overview-stats .ix-stat-note", "95.2% cache read")
    end

    test "a window with an hour folded before Input was recorded reads — and no share",
         %{conn: conn} do
      settle_cached!(DateTime.add(DateTime.utc_now(), -2 * 3600, :second))

      Repo.update_all(from(l in "ledger_rollups", where: l.resolved_model == "tile-model"),
        set: [total_input_tokens: nil, uncached_input_tokens: nil, cache_write_tokens: nil]
      )

      :ok = Overview.reconcile()
      {:ok, view, _html} = live(conn, ~p"/organization")

      refute has_element?(view, ~s(#overview-stats [data-tip="52,512"]))
      refute has_element?(view, ~s(#overview-stats [data-tip="12"]))
      refute has_element?(view, "#overview-stats .ix-stat-note", "cache read")
    end
  end

  describe "rendering what the aggregator publishes" do
    test "compact headlines retain exact values in keyboard-accessible tooltips", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")
      broadcast(%{input_tokens: 2_560_001, total_input_tokens: 2_560_001, cost_usd: "0.12345"})
      settled(view)

      assert has_element?(view, ~s(#overview-stats [data-tip="2,560,001"]), "2.56M")
      assert has_element?(view, ~s(#overview-stats [data-tip="$0.12345"]), "$0.12")
      assert has_element?(view, ~s(#overview-stats [data-tip="$0.12345"] [tabindex="0"]))

      refute has_element?(view, "#overview-models")
    end

    test "traffic appears without the page asking for it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast(%{resolved_model: "published-model"})

      settled(view)
      assert has_element?(view, "p.page-scope", "1 request")
    end

    test "the Sessions tile opens Sessions and an hour bar opens its requests", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast(%{resolved_model: "published-model"})
      settled(view)

      assert has_element?(view, ~s(a#stat-sessions[href="/sessions?via=overview&window=week"]))
      refute has_element?(view, ~s(#overview-stats a[href="/spend"]))

      [bar] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(#overview-histogram a[href^="/requests"]))
        |> Enum.map(&(LazyHTML.attribute(&1, "href") |> List.first()))
        |> Enum.take(-1)

      assert bar =~ ~r{^/requests\?from=.*&to=.*&via=overview$}

      {:ok, requests, _html} = live(conn, bar)
      assert has_element?(requests, "#filter-chip-window", "Between")
      assert has_element?(requests, "#scope-via", "Overview")
    end

    test "request volume is the shared chart: one mark per hour, drills only where there is traffic",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")
      previous = DateTime.add(DateTime.utc_now(), -1, :hour)
      broadcast(%{requested_at: previous})
      broadcast()
      broadcast()
      settled(view)

      chart = view |> render() |> LazyHTML.from_fragment()
      marks = LazyHTML.query(chart, ~s(#overview-histogram rect[data-series="Requests"]))
      counts = Enum.map(marks, &(&1 |> LazyHTML.text() |> String.trim()))

      # Every hour is a named mark, empty ones included; two carry requests.
      assert length(counts) > 2
      assert Enum.count(counts, &(&1 =~ ~r/· 1$/)) == 1
      assert Enum.count(counts, &(&1 =~ ~r/· 2$/)) == 1
      assert Enum.count(counts, &(&1 =~ ~r/· 0$/)) == length(counts) - 2

      links = LazyHTML.query(chart, ~s(#overview-histogram a[href^="/requests?from="]))
      assert Enum.count(links) == 2

      # The same figures are one click away as a table.
      assert has_element?(view, "#overview-volume-viz-show-table")
      assert has_element?(view, "#overview-volume-rows", "Requests")
    end

    test "an unpriced row renders UNPRICED rather than a zero", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast(%{unpriced: true, cost_usd: nil, saving_usd: nil, baseline_unpriced: true})

      # One request, none priced: the shared hint says so outright rather
      # than calling a wholly unknown figure "partial".
      assert settled(view) =~ "no price matched any of the 1 requests"
      refute render(view) =~ "$0.00"

      # Nothing priced: the tile says so and links to the operation that
      # loads provider prices, not to the overrides form.
      assert has_element?(view, "#overview-nothing-priced", "Nothing priced yet")

      assert has_element?(
               view,
               ~s(#overview-spend a#overview-spend-pricing[href="/configure/instance?tab=operations#operation-card-pricing_seed"]),
               "Refresh provider pricing"
             )

      # With nothing priced, loading prices is the tile's one next step.
      refute has_element?(view, "a#overview-spend")

      # Nothing priced is under half priced: the token tile leads and Spend
      # is a labelled subtotal.
      assert has_element?(view, "#overview-tokens.ix-stat-hero")
      refute has_element?(view, "#overview-spend.ix-stat-hero")
      assert has_element?(view, "#overview-spend", "Spend, subtotal")
    end

    test "under half priced the token tile leads and Spend states its coverage", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast()
      broadcast(%{unpriced: true, cost_usd: nil, saving_usd: nil, baseline_unpriced: true})
      broadcast(%{unpriced: true, cost_usd: nil, saving_usd: nil, baseline_unpriced: true})
      _ = settled(view)

      assert has_element?(view, "#overview-tokens.ix-stat-hero")
      assert has_element?(view, "#overview-spend", "Spend, subtotal")
      assert has_element?(view, "#overview-spend", "1 of 3 requests priced")
      refute has_element?(view, "#overview-nothing-priced")

      # Half or more priced hands the hero back to Spend.
      broadcast()
      broadcast()
      _ = settled(view)

      assert has_element?(view, "#overview-spend.ix-stat-hero")
      refute has_element?(view, "#overview-tokens.ix-stat-hero")
      refute has_element?(view, "#overview-spend", "Spend, subtotal")
    end

    test "request volume is not drawn in the cloud route colour", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")
      broadcast()
      _ = settled(view)

      refute view |> element("#overview-volume") |> render() =~ "route-cloud"
      assert has_element?(view, "#overview-volume #overview-histogram rect[data-series=Requests]")
    end

    test "a priced window keeps its spend figure and draws no pricing link", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast()
      _ = settled(view)

      refute has_element?(view, "#overview-nothing-priced")
      refute has_element?(view, "#overview-spend-pricing")

      # A priced total opens its own breakdown over the same scope.
      assert has_element?(view, ~s(a#overview-spend[href="/spend?via=overview&window=week"]))
    end

    test "reported drift is surfaced to the reader", %{conn: conn} do
      # Nothing wrote this row to Postgres, so the reconcile disagrees with the
      # fold — and the page has to say so rather than quietly showing the
      # corrected figure.
      {:ok, view, _html} = live(conn, ~p"/organization")

      broadcast()
      assert settled(view) =~ "1 new"

      :ok = Overview.reconcile()
      _ = :sys.get_state(view.pid)

      assert render(view) =~ "drifted from the ledger"
      assert has_element?(view, "#overview-drift")
    end
  end

  describe "a gateway with no traffic yet" do
    setup do
      Ixway.GlobalState.isolate()
    end

    test "the empty state links the three steps to a first request", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?window=hour")
      render_async(view)

      assert has_element?(view, "#overview-empty")

      assert has_element?(
               view,
               ~s(#overview-get-started-backend[href="/configure/providers?new=provider&tab=cloud"])
             )

      assert has_element?(view, ~s(#overview-get-started-key[href="/me/keys/connect"]))

      assert has_element?(
               view,
               ~s(#overview-get-started-key-settings[href="/configure/access?tab=credentials"])
             )

      assert has_element?(view, ~s(#overview-get-started-harness[href="/me/keys/connect"]))
    end

    # Connect a harness admits an org-wide reader only.
    test "a reader Connect refuses gets the steps without its buttons", %{conn: conn} do
      leader =
        Ixway.AccountsFixtures.user_fixture(%{
          role: "leader",
          people_read: true,
          content_read: false,
          export_aggregate: true
        })

      {:ok, view, _html} = live(log_in_user(conn, leader), ~p"/organization?window=hour")
      render_async(view)

      assert has_element?(view, "#overview-get-started")
      refute has_element?(view, ~s(a[href="/me/keys/connect"]))
    end

    test "historical requests keep first-client guidance off an empty hour", %{conn: conn} do
      emit(
        model: "previously-used",
        backend: "archived-backend",
        at: DateTime.add(DateTime.utc_now(), -37, :day)
      )

      Observe.sync()
      {:ok, view, _} = live(conn, ~p"/organization?window=hour")
      render_async(view)
      assert has_element?(view, "#overview-widen-window")
      refute has_element?(view, "#overview-get-started")
    end

    test "a configured gateway with an empty window gets one line, not the guide", %{conn: conn} do
      configure_gateway!()

      {:ok, view, _html} = live(conn, ~p"/organization?window=day")

      assert has_element?(view, "#overview-empty", "No requests in the last 24 hours")
      refute has_element?(view, "#overview-get-started")

      assert has_element?(
               view,
               ~s(#overview-widen-window[href="/organization?window=week"]),
               "Show 7 days"
             )
    end

    test "a filtered window with nothing in it does not offer setup", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?model=nothing-by-this-name")

      assert has_element?(view, "#overview-empty")
      refute has_element?(view, "#overview-get-started")
    end
  end

  describe "windows" do
    test "mounting costs no query", %{conn: conn} do
      # The figures come from a call into memory, so opening the dashboard is
      # as fast against a large ledger as an empty one.
      configure_gateway!()
      parent = self()

      queries =
        count_queries(fn ->
          {:ok, view, _html} = live(conn, ~p"/organization")
          send(parent, {:view_pid, view.pid})
        end)

      assert_received {:view_pid, view_pid}
      mount = overview_queries(queries, [self(), view_pid])

      assert mount == [],
             "mount aggregated the ledger instead of reading the aggregator:\n" <>
               Enum.map_join(mount, "\n", &("  " <> &1))
    end

    test "switching windows costs no query either", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      queries =
        count_queries(fn ->
          pick_window(view, "hour")
          pick_window(view, "day")
        end)

      switching = overview_queries(queries, [self(), view.pid])

      assert switching == [],
             "switching windows aggregated the ledger #{length(switching)} time(s)"

      # The window is URL state; a non-default window rides in it.
      assert_patch(view, "/organization?window=day")
    end

    test "a broadcast for a window the viewer left is ignored", %{conn: conn} do
      # Every node publishes all three windows. A stale one arriving after a
      # switch must not overwrite the window actually on screen.
      {:ok, view, _html} = live(conn, ~p"/organization")
      pick_window(view, "hour")

      send(view.pid, {:overview, :week, week_snapshot()})

      refute has_element?(view, "p.page-scope", "99 requests")
    end

    test "the heading states its scope and supplies context for Search / Ask", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      assert has_element?(view, "p.page-scope", "7d")
      assert has_element?(view, "[data-page-ask-context]")
      assert has_element?(view, "#overview-volume #overview-histogram")
      assert has_element?(view, "#overview-volume-viz-show-table")
    end

    test "a broadcast for the current window is applied", %{conn: conn} do
      # The control for the test above: same message shape, right window.
      {:ok, view, _html} = live(conn, ~p"/organization")

      send(view.pid, {:overview, :week, week_snapshot()})

      assert has_element?(view, "p.page-scope", "99 requests")
    end
  end

  # ADR-0064: any clause set takes the page off the fold and onto a
  # throttled query lane, and the heading says which it is on.
  describe "the query lane" do
    setup do
      emit(model: "lane-model-a", backend: "lane-backend")
      emit(model: "lane-model-b", backend: "lane-backend")
      Observe.sync()
      # After the sync: derivation classifies on its own pass, and would
      # overwrite a class set before it ran.
      classify("lane-model-a", "main")
      classify("lane-model-b", "ixway_extraction")
      :ok = Overview.reconcile()
      :ok
    end

    test "the tiles compare against the previous window, never against an unpriced one", %{
      conn: conn
    } do
      eight_days_ago = DateTime.add(DateTime.utc_now(), -8, :day)
      emit(model: "lane-model-a", backend: "lane-backend", at: eight_days_ago)
      emit(model: "lane-model-a", backend: "lane-backend", at: eight_days_ago)
      Observe.sync()

      {:ok, view, _html} = live(conn, ~p"/organization?window=week&model=lane-model-a")
      render_async(view)

      # One request this week against two the week before.
      assert has_element?(view, "#stat-sessions", "−50.0% vs previous")

      # These models have no price: comparing partial totals would look
      # measured, so the money tiles draw no delta at all.
      refute has_element?(view, "#overview-spend", "vs previous")
      refute has_element?(view, "#overview-saved", "vs previous")
    end

    test "an unbounded window has nothing to compare against", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?window=all&model=lane-model-a")
      render_async(view)

      refute has_element?(view, "#stat-sessions", "vs previous")
    end

    test "a URL filter narrows the figures and the pulse becomes a stamp", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?window=week&not[class]=ixway_extraction")

      assert has_element?(view, "#overview-filtered", "filtered · read")
      refute has_element?(view, "#overview-live")
      assert has_element?(view, "#filter-chip-class-ixway_extraction", "Class ≠ Ixway extraction")

      assert has_element?(view, "p.page-scope", "1 request")

      # The Sessions drill carries the page's clauses along.
      assert has_element?(
               view,
               ~s(a#stat-sessions[href="/sessions?not[class]=ixway_extraction&via=overview&window=week"])
             )
    end

    test "a model clause is answered from the ledger rollups", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?model=lane-model-b")

      assert has_element?(view, "p.page-scope", "1 request")

      assert has_element?(
               view,
               ~s(#overview-filtered[title="Every figure answered from the hour rollups"])
             )
    end

    # On the query lane the select's options carry the window's counts; the
    # fold lane's mount reads none, so it shows plain options.
    test "the query lane's controls count their values over the window", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?model=lane-model-b")

      assert has_element?(
               view,
               ~s(#filter-model option[value="lane-model-a"]),
               "lane-model-a (1)"
             )

      assert has_element?(
               view,
               ~s(#filter-model option[value="lane-model-b"]),
               "lane-model-b (1)"
             )

      assert has_element?(view, "#overview-filters option", "Main (1)")

      view |> element("#filter-chip-model-lane-model-b-remove") |> render_click()
      assert has_element?(view, ~s(#filter-model option[value="lane-model-a"]), "lane-model-a")
      refute has_element?(view, ~s(#filter-model option[value="lane-model-a"]), "(1)")
    end

    test "taking the chip off returns the page to the fold lane", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?model=lane-model-b")
      assert has_element?(view, "#overview-filtered")

      view |> element("#filter-chip-model-lane-model-b-remove") |> render_click()
      assert_patch(view, "/organization")

      assert has_element?(view, "#overview-live")
      refute has_element?(view, "#overview-filtered")
      assert has_element?(view, "p.page-scope", "2 requests")
    end

    test "a filter change from the bar patches the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization")

      view
      |> element("#overview-filters")
      |> render_change(%{
        "model" => "lane-model-a",
        "_target" => ["model"]
      })

      assert_patch(view, "/organization?model=lane-model-a")
      assert has_element?(view, "#overview-filtered")
      assert has_element?(view, "p.page-scope", "1 request")

      view |> element("#filter-clear") |> render_click()
      assert_patch(view, "/organization")
      assert has_element?(view, "#overview-live")
    end

    test "a dimension this page cannot apply is an ignored chip, never a silent slice", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/organization?activity=fix")

      assert has_element?(view, "#filter-invalid")
      assert has_element?(view, "#filter-ignored-activity", "ignored activity=fix")
      # The whole population, on the fold lane: the ignored chip is not a clause.
      assert has_element?(view, "#overview-live")
      assert has_element?(view, "p.page-scope", "2 requests")
    end

    test "a settle refreshes the query lane on the throttle, not per event", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/organization?model=lane-model-a")
      assert has_element?(view, "p.page-scope", "1 request")

      emit(model: "lane-model-a", backend: "lane-backend")
      Observe.sync()
      classify("lane-model-a", "main")

      # A broadcast within the throttle leaves the figures where they were.
      settled(view)
      assert has_element?(view, "p.page-scope", "1 request")

      # Age the read past the throttle; the next broadcast re-reads.
      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns.read_at, DateTime.add(DateTime.utc_now(), -60, :second))
      end)

      broadcast(%{resolved_model: "lane-model-a"})
      settled(view)
      assert has_element?(view, "p.page-scope", "2 requests")
    end
  end

  # The picker is part of the filter form: a preset click posts the form,
  # which patches the URL, which re-enters the lane.
  defp pick_window(view, preset) do
    view
    |> element("#overview-filters")
    |> render_change(%{"window" => preset, "_target" => ["window"]})
  end

  defp emit(opts) do
    model = Keyword.fetch!(opts, :model)
    at = Keyword.get_lazy(opts, :at, &DateTime.utc_now/0)

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "lane-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      # Capped, so it classifies as a conversation turn: a bare body is a
      # probe, and the session index's default hides a session of probes alone.
      request_body: ~s({"model":"#{model}","max_tokens":4096,"messages":[]}),
      response_body: ~s({"usage":{"input_tokens":100,"output_tokens":10}}),
      requested_model: model,
      resolved_model: model,
      backend_id: Keyword.fetch!(opts, :backend),
      egress_path: :passthrough
    })
  end

  defp classify(model, class) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.resolved_model == ^model),
      set: [request_class: class]
    )
  end

  defp week_snapshot do
    %{
      summary: %{
        requests: 99,
        errors: 0,
        unpriced: 0,
        baseline_unpriced: 0,
        interrupted: 0,
        cost_usd: nil,
        saving_usd: nil,
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        from: DateTime.utc_now()
      },
      hourly: [],
      models: [
        %{
          model: "wrong-window-model",
          backend_id: "b",
          requests: 99,
          unpriced: 0,
          cost_usd: nil,
          input_tokens: 0,
          output_tokens: 0
        }
      ],
      keys: [],
      identities: [],
      live_rows: 0,
      drift: nil
    }
  end

  # The aggregator coalesces, so a fold is not published synchronously with
  # the broadcast that caused it. Forcing the publish and then flushing the
  # view's mailbox is deterministic; waiting out the interval would be
  # asserting on the clock.
  defp settled(view) do
    _published = Overview.flush()
    _ = :sys.get_state(view.pid)
    render(view)
  end

  # Queries the *overview's mount* is responsible for: ledger reads made by
  # the test process (the disconnected render) or the LiveView process.
  # Authentication legitimately loads the current user on mount, and counting
  # that would make this assert something the page does not control. The
  # tiles' previous-window comparison runs afterwards in its own async process
  # and reads the hour rollups (`Ixway.Observe.SliceTest`), so it is not a
  # mount cost.
  defp overview_queries(queries, pids) do
    for {query, pid} <- queries,
        String.contains?(query, "gateway_requests"),
        pid in pids,
        do: query
  end

  defp configure_gateway! do
    Ixway.Gateway.Registry.put_backend(%Ixway.Gateway.Backend{
      id: "onboarding-probe",
      engine: :vllm,
      base_url: "http://127.0.0.1:9",
      resource_group: "onboarding-probe"
    })

    on_exit(fn -> Ixway.Gateway.Registry.delete_backend("onboarding-probe") end)

    {:ok, _key, _token} =
      Keys.create_key(%{name: "onboarding-probe-#{System.unique_integer([:positive])}"})
  end
end
