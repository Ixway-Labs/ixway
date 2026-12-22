defmodule IxwayWeb.PageTabsTest do
  @moduledoc """
  A tab keeps the reader's context (`IxwayWeb.Layouts.page_tabs/1`): the
  window, and the filters both pages read as the same field, spelled the
  way the target spells its own URL — and nothing that belongs to the page
  the reader is leaving.

  Sync, like `IxwayWeb.ShellTest`: the spend page reads named singletons
  that outlive the SQL sandbox.
  """

  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Plug.Conn.Query

  setup :register_and_log_in_user

  describe "the time window" do
    test "Spend's window reaches Prompt cache, and the page lands on it", %{conn: conn} do
      {:ok, spend, _html} = live(conn, ~p"/spend?window=month")

      assert href(spend, :cache) == "/cache?window=month"
      # The page's own tab keeps it too, rather than resetting the page.
      assert href(spend, :spend) == "/spend?window=month"

      {:ok, cache, _html} = follow(spend, :cache, conn)
      assert has_element?(cache, "#filter-window-month[checked]")
    end

    test "seven days on Spend is seven days on Prompt cache", %{conn: conn} do
      {:ok, spend, _html} = live(conn, ~p"/spend?window=week")

      # Seven days is Prompt cache's own default, so its address says
      # nothing more than the path — and that is where it lands.
      assert href(spend, :cache) == "/cache"

      {:ok, cache, _html} = follow(spend, :cache, conn)
      assert has_element?(cache, "#filter-window-week[checked]")
    end

    test "a calendar window crosses by name", %{conn: conn} do
      {:ok, cache, _html} = live(conn, ~p"/cache?window=this_month")
      assert href(cache, :spend) == "/spend?window=this_month"
    end

    test "a custom from/to is carried as the same instants", %{conn: conn} do
      range = %{"from" => "2026-09-01T00:00:00Z", "to" => "2026-09-10T12:30:17Z"}
      {:ok, spend, _html} = live(conn, ~p"/spend?#{range}")

      assert query(href(spend, :cache)) == range

      {:ok, cache, _html} = follow(spend, :cache, conn)

      assert has_element?(
               cache,
               ~s(#filter-from input[name="from"][value="2026-09-01T00:00:00"])
             )

      assert has_element?(cache, ~s(#filter-to input[name="to"][value="2026-09-10T12:30:17"]))
    end

    test "Purpose and Outputs carry the window", %{conn: conn} do
      {:ok, insights, _html} = live(conn, ~p"/insights?window=month")

      assert href(insights, :insights) == "/insights?window=month"
      assert href(insights, :outputs) == "/outputs?window=month"

      {:ok, outputs, _html} = live(conn, ~p"/outputs?window=day")
      assert href(outputs, :insights) == "/insights?window=day"

      {:ok, landed, _html} = follow(outputs, :insights, conn)
      assert has_element?(landed, "#filter-window-day[checked]")
    end

    test "Waste keeps the Spend tabs, and they carry its window", %{conn: conn} do
      {:ok, spend, _html} = live(conn, ~p"/spend?window=month")
      assert href(spend, :waste) == "/waste?window=month"

      {:ok, waste, _html} = follow(spend, :waste, conn)
      assert has_element?(waste, "#page-tab-waste[aria-current=page]")
      assert href(waste, :spend) == "/spend?window=month"
    end

    test "Recurring work keeps the Findings tabs, and they carry its window", %{conn: conn} do
      {:ok, repeats, _html} = live(conn, ~p"/inference-debt?method=repeats&window=day")
      assert href(repeats, :debt) == "/inference-debt?window=day"
      refute has_element?(repeats, "#page-tab-repetition")

      {:ok, debt, _html} = follow(repeats, :debt, conn)
      assert has_element?(debt, "#page-tab-debt[aria-current=page]")

      assert has_element?(
               debt,
               ~s(#debt-method-repeats[href="/inference-debt?method=repeats&window=day"])
             )
    end

    test "the Agents pages keep the window between them", %{conn: conn} do
      {:ok, composition, _html} = live(conn, ~p"/agents/composition?window=day")
      assert href(composition, :mcp) == "/agents/mcp-servers?window=day"
      assert href(composition, :skills) == "/agents/skills?window=day"

      {:ok, mcp, _html} = follow(composition, :mcp, conn)
      assert has_element?(mcp, "#filter-window-day[checked]")

      {:ok, skills, _html} = live(conn, ~p"/agents/skills?window=quarter")
      assert href(skills, :composition) == "/agents/composition?window=quarter"

      {:ok, composition, _html} = follow(skills, :composition, conn)
      assert has_element?(composition, "#filter-window-quarter[checked]")
    end
  end

  describe "filters" do
    test "a filter the target does not read is dropped, not carried", %{conn: conn} do
      params = %{"window" => "month", "key" => "alpha", "class" => "subagent"}
      {:ok, spend, _html} = live(conn, ~p"/spend?#{params}")

      # Prompt cache lists a key filter and no class filter.
      assert query(href(spend, :cache)) == %{"window" => "month", "key" => "alpha"}
      assert query(href(spend, :spend)) == params

      # It lands narrowed to the key, with no ignored chip for the class.
      {:ok, cache, _html} = follow(spend, :cache, conn)
      assert has_element?(cache, "#scope-banner", "Key: alpha")
      refute has_element?(cache, "[id^=filter-ignored-]")
    end

    test "a name two pages share is carried only when it is the same field", %{conn: conn} do
      session = Ecto.UUID.generate()
      turn = Ecto.UUID.generate()
      params = %{"session" => session, "id" => turn, "key" => "alpha", "window" => "day"}

      # "kind" is an output kind and a labeled product kind, which are not
      # the same thing, and Purpose reads neither a session nor an output id,
      # so only the key and the window cross.
      {:ok, outputs, _html} = live(conn, ~p"/outputs?#{Map.put(params, "kind", "commit")}")

      assert query(href(outputs, :insights)) == %{"key" => "alpha", "window" => "day"}
      assert query(href(outputs, :outputs)) == Map.put(params, "kind", "commit")
    end

    test "a page's default chip stays behind", %{conn: conn} do
      {:ok, insights, _html} = live(conn, ~p"/insights?window=month&key=alpha")

      # The tabs carry the reader's key and window, and the target applies
      # its own defaults.
      assert query(href(insights, :outputs)) == %{"window" => "month", "key" => "alpha"}
    end
  end

  describe "page-local state" do
    test "a page's own params and the via origin are never carried", %{conn: conn} do
      {:ok, composition, _html} =
        live(conn, ~p"/agents/composition?window=month&tool=Bash&via=spend&key=alpha")

      assert query(href(composition, :mcp)) == %{"window" => "month", "key" => "alpha"}
      assert query(href(composition, :composition)) == %{"window" => "month", "key" => "alpha"}
    end

    test "sort and paging are not carried, even when a URL spells them", %{conn: conn} do
      # Neither is URL state here; a hand-written one is ignored on this page
      # and goes no further.
      {:ok, spend, _html} = live(conn, ~p"/spend?window=month&sort=cost_usd&page=2")

      assert href(spend, :cache) == "/cache?window=month"
      assert href(spend, :spend) == "/spend?window=month"
    end
  end

  describe "pages whose window is a billing period" do
    test "Reconcile takes a window only when it is exactly one calendar month", %{
      conn: conn
    } do
      {:ok, spend, _html} = live(conn, ~p"/spend?window=last_month")
      assert href(spend, :reconcile) == "/spend/reconcile?window=last_month"

      july = %{"from" => "2026-07-01T00:00:00Z", "to" => "2026-08-01T00:00:00Z"}
      {:ok, spend, _html} = live(conn, ~p"/spend?#{july}")
      assert query(href(spend, :reconcile)) == july

      {:ok, cache, _html} = live(conn, ~p"/cache?window=last_month")
      assert href(cache, :reconcile) == "/spend/reconcile?window=last_month"

      # This month runs to now, not to the month's end; thirty days is not a
      # month at all; a range a second short of one is not one either.
      for params <- [
            %{"window" => "this_month"},
            %{"window" => "month"},
            %{"from" => "2026-07-01T00:00:00Z", "to" => "2026-07-31T23:59:59Z"}
          ] do
        {:ok, spend, _html} = live(conn, ~p"/spend?#{params}")
        assert href(spend, :reconcile) == "/spend/reconcile", inspect(params)
      end
    end
  end

  defp href(view, tab) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#page-tab-#{tab}")
    |> LazyHTML.attribute("href")
    |> then(fn [href] -> href end)
  end

  defp query(href), do: href |> URI.parse() |> Map.get(:query) |> Query.decode()

  defp follow(view, tab, conn),
    do: view |> element("#page-tab-#{tab}") |> render_click() |> follow_redirect(conn)
end
