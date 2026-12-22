defmodule IxwayWeb.Gateway.PerformanceLiveTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  setup :register_and_log_in_user

  defp insert!(attrs) do
    at = Keyword.fetch!(attrs, :at)
    started = DateTime.add(at, round(attrs[:added_ms] * 1000), :microsecond)

    %RequestRecord{
      status: Keyword.get(attrs, :status, "ok"),
      http_status: Keyword.get(attrs, :http_status, 200),
      interrupted: false,
      requested_at: at,
      inserted_at: at,
      upstream_started_at: started,
      first_byte_at: DateTime.add(started, attrs[:upstream_ms] * 1000, :microsecond),
      backend_id: "page-backend",
      chain_id: "perf-page-#{System.unique_integer([:positive])}",
      chain_seq: 1,
      idempotency_key: :crypto.strong_rand_bytes(32),
      row_hash: :crypto.strong_rand_bytes(32),
      unpriced: true
    }
    |> Repo.insert!()
  end

  test "the page paints skeletons, then the data", %{conn: conn} do
    at = DateTime.add(DateTime.utc_now(), -2, :hour)
    for ms <- [100, 200, 300], do: insert!(at: at, added_ms: ms, upstream_ms: ms * 2)
    insert!(at: at, added_ms: 100, upstream_ms: 100, status: "upstream_error", http_status: 502)

    {:ok, view, html} = live(conn, ~p"/gateway")

    # The dead render is the skeleton; the connected view may already have landed.
    assert html =~ "performance-skeleton"
    refute html =~ "performance-data"

    render_async(view)

    refute has_element?(view, "#performance-skeleton")
    assert has_element?(view, "#performance-added-p50", "150ms")
    assert has_element?(view, "#performance-error-rate", "25")

    assert has_element?(
             view,
             "#performance-health-page-backend [data-kind=backend_health][data-status=failing]",
             "Failing"
           )

    assert has_element?(view, "#performance-upstream-bars", "page-backend")
    assert has_element?(view, "#performance-failures-table")
    assert has_element?(view, "#performance-added-viz")
  end

  test "the error tile drills to exactly its numerator over all recorded requests", %{conn: conn} do
    at = DateTime.add(DateTime.utc_now(), -2, :hour)

    rows =
      for {status, code} <- [
            {"ok", 200},
            {"client_cancelled", 200},
            {"upstream_error", 503},
            {"gateway_error", 429},
            {"client_cancelled", 429}
          ] do
        insert!(at: at, added_ms: 0.625, upstream_ms: 1, status: status, http_status: code)
      end

    old =
      insert!(
        at: DateTime.add(at, -2, :day),
        added_ms: 3,
        upstream_ms: 7,
        status: "gateway_error",
        http_status: 500
      )

    {:ok, view, _} = live(conn, ~p"/gateway?window=24h")
    render_async(view)
    assert has_element?(view, "#performance-added-p50", "625µs")
    assert has_element?(view, "#performance-error-rate", "60.0%")

    {:ok, requests, _} =
      view |> element("#performance-error-rate") |> render_click() |> follow_redirect(conn)

    for row <- Enum.drop(rows, 2),
        do: assert(has_element?(requests, "a[href*='/requests/#{row.id}']"))

    for row <- [old | Enum.take(rows, 2)],
        do: refute(has_element?(requests, "a[href*='/requests/#{row.id}']"))
  end

  test "an empty window renders dashes, never zero", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")
    render_async(view)

    assert has_element?(view, "#performance-added-p50", "—")
    assert has_element?(view, "#performance-added-p50", "p95 —")
    assert has_element?(view, "#performance-error-rate", "—")
    refute has_element?(view, "#performance-added-line")
  end

  test "the window defaults to 7d, switches to 24h, and old rows fall out", %{conn: conn} do
    insert!(at: DateTime.add(DateTime.utc_now(), -3, :day), added_ms: 400, upstream_ms: 10)

    {:ok, view, _} = live(conn, ~p"/gateway")
    assert has_element?(view, "#performance-window-week[checked]")
    assert has_element?(view, "#performance-window-hour")
    refute has_element?(view, "#performance-window-month")
    render_async(view)
    assert has_element?(view, "#performance-added-p50", "400ms")
    assert has_element?(view, "#performance-scope", "7d · 1 request")

    view |> element("#performance-filters") |> render_change(%{"window" => "day"})
    assert_patch(view, ~p"/gateway?window=day")
    assert has_element?(view, "#performance-added-p50")
    refute has_element?(view, "#performance-skeleton")
    render_async(view)
    assert has_element?(view, "#performance-window-day[checked]")
    assert has_element?(view, "#performance-scope", "24h")
    assert has_element?(view, "#performance-added-p50", "—")
  end

  test "old and wide window links still open and say what was read", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway?window=24h")
    render_async(view)
    assert has_element?(view, "#performance-window-day[checked]")
    assert has_element?(view, "#performance-scope", "24h")

    {:ok, view, _} = live(conn, ~p"/gateway?window=month")
    render_async(view)
    assert has_element?(view, "#performance-window-month[checked]")
    # The report holds seven days; the scope line names the span it read.
    assert has_element?(view, "#performance-scope", "7d")
  end

  test "performance and traffic share the overview and preserve old bookmarks", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/gateway")

    assert has_element?(view, "#performance-heading", "Performance")
    assert has_element?(view, "#traffic-flow")
    assert redirected_to(get(conn, "/fleet/traffic")) == "/gateway"

    assert redirected_to(get(conn, "/gateway/performance?window=24h")) ==
             "/gateway?window=24h#performance"

    assert redirected_to(get(conn, "/gateway/performance?window[]=unknown")) ==
             "/gateway#performance"
  end
end
