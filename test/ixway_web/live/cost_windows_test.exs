defmodule IxwayWeb.CostWindowsTest do
  @moduledoc """
  Every Cost page offers the same window presets, calendar months included,
  so a figure read on one page can be read over the same period on the
  next — and a drill between them keeps the window.

  Async false: the pages read `Ixway.Observe.Overview` and application
  config, which are shared.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.Observe
  alias Ixway.Observe.Overview
  alias Ixway.Query
  alias Ixway.Query.{Scope, Spec}
  alias IxwayWeb.Filters

  setup :register_and_log_in_user

  setup do
    on_exit(&Observe.sync/0)
    :ok = Overview.reconcile()
    :ok
  end

  # The Money pages. /workforce is an Organization page, with its own set.
  @pages ~w(/spend /cache /savings /waste /inference-debt)

  test "every Money page offers 7d, 30d and the month choice, and nothing else", %{conn: conn} do
    for path <- @pages do
      {:ok, view, _html} = live(conn, path)
      render_async(view, 5_000)

      for preset <- Filters.money_presets() -- [:calendar_month] do
        assert has_element?(view, "#filter-window-#{preset}"), "#{path} lacks #{preset}"
      end

      assert has_element?(view, "#filter-month"), "#{path} lacks the month field"

      for gone <- ~w(hour day quarter year all) do
        refute has_element?(view, "#filter-window-#{gone}"), "#{path} offers #{gone}"
      end
    end
  end

  test "a month is picked, patched into the URL as a range and read on every page", %{conn: conn} do
    month = Date.utc_today() |> Date.to_iso8601() |> binary_part(0, 7)

    for path <- @pages do
      {:ok, view, _html} = live(conn, path)
      render_async(view, 5_000)

      view
      |> element("form[id$='-filters']")
      |> render_change(%{"month" => month, "_target" => ["month"]})

      assert assert_patch(view) =~ "from="
    end
  end

  test "a window that arrives by link still shows, checked, on every page", %{conn: conn} do
    for path <- @pages, window <- ~w(this_month quarter all) do
      {:ok, view, _html} = live(conn, path <> "?window=" <> window)
      render_async(view, 5_000)

      assert has_element?(view, "#filter-window-#{window}[checked]"), "#{path} hides #{window}"
    end
  end

  test "spend over a calendar month reads the query lane, not a fold it does not keep", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/spend?window=last_month")

    assert has_element?(view, "#spend-filtered", "filtered")
    refute has_element?(view, "#spend-live")
    assert has_element?(view, "#filter-window-last_month[checked]")
  end

  test "a person's row on Spend opens Workforce over the same window", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/spend?window=month")

    row = %{
      id: Ecto.UUID.generate(),
      requested_at: DateTime.utc_now(),
      requested_model: "window-model",
      resolved_model: "window-model",
      backend_id: "window-backend",
      status: "ok",
      http_status: 200,
      stream: false,
      input_tokens: 10,
      output_tokens: 1,
      cache_read_tokens: 0,
      cost_usd: "0.10",
      unpriced: false,
      saving_usd: nil,
      baseline_unpriced: true,
      interrupted: false,
      session_id: "window-session"
    }

    Phoenix.PubSub.broadcast(Ixway.PubSub, Observe.tail_topic(), {:gateway_request, row})
    _published = Overview.flush()
    _ = :sys.get_state(view.pid)

    assert has_element?(
             view,
             ~s(#people-unattributed a[href="/workforce?principal=unattributed&via=spend&window=month"])
           )

    # The summary's own drill carries the remainder to Workforce over the
    # same window.
    assert has_element?(
             view,
             ~s(#spend-people-summary-drill[href^="/workforce"][href*="window=month"])
           )
  end

  test "every Cost page's Explore link asks a question the planner accepts", %{conn: conn} do
    for path <- ~w(/spend /cache /workforce /savings /waste) do
      {:ok, view, _html} = live(conn, path <> "?window=this_month")
      render_async(view, 5_000)

      hrefs =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a[id$='-explore']")
        |> LazyHTML.attribute("href")

      assert hrefs != [], "#{path} has no Explore link"

      for href <- hrefs do
        %{"spec" => json} = href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
        assert {:ok, spec} = Spec.parse(Jason.decode!(json)), "#{path}: #{json}"
        assert spec.filter.time_range.window == :this_month
        assert {:ok, _plan} = Query.plan(spec, Scope.universal()), "#{path}: #{json}"
      end
    end
  end

  test "Spend's tables open in Explore over the page's window, and say so past the cap", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/spend?window=quarter")

    href =
      view
      |> element("a#spend-models-explore")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> hd()

    %{"spec" => json} = href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    spec = Jason.decode!(json)

    assert spec["time_range"] == %{"window" => "quarter"}
    assert spec["group_by"] == ["model", "backend"]
    assert %{"sum" => "cost_usd"} in spec["aggregate"]

    # A year is wider than the query surface covers: the link says why
    # instead of landing the reader on a refusal.
    {:ok, view, _html} = live(conn, ~p"/spend?window=year")
    refute has_element?(view, "a#spend-models-explore")
    assert has_element?(view, "span#spend-models-explore", "over 90 days")
  end
end
