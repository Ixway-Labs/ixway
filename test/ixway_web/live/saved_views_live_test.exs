defmodule IxwayWeb.SavedViewsLiveTest do
  @moduledoc """
  Saved views in the pages (ADR-0217): the heading control saves, opens,
  updates, reverts, renames and deletes a view of the page the reader is on;
  the header lists the reader's views across pages; `/views` lists, renames
  and deletes them; and no other account ever sees or acts on a view, even
  with forged event params.
  """
  # Not async: Spend reads `Ixway.Observe.Overview`, a named singleton.
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe.Overview
  alias Ixway.SavedViews
  alias Ixway.SavedViews.SavedView

  setup :register_and_log_in_user

  setup do
    :ok = Overview.reconcile()
    :ok
  end

  defp text(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()

  defp save_from_dialog(view, name) do
    view |> element("#saved-view-new") |> render_click()
    assert has_element?(view, "#saved-view-dialog")
    view |> form("#saved-view-form", %{"name" => name}) |> render_submit()
  end

  defp only_view(user) do
    assert [%SavedView{} = view] = SavedViews.list(user)
    view
  end

  describe "Spend" do
    test "saves the page's address, window and filters, and nothing else", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/spend?window=month&model=~opus&via=insights")

      assert text(view, "#saved-view-toggle") =~ "Saved views"
      refute has_element?(view, "#saved-view-current")

      view |> element("#saved-view-new") |> render_click()
      assert text(view, "#saved-view-window") =~ "In the last 30 days"
      assert text(view, "#saved-view-chips") =~ "opus"

      view |> form("#saved-view-form", %{"name" => "Opus spend"}) |> render_submit()

      saved = only_view(user)
      assert saved.page == "spend"
      assert saved.params == %{"window" => "month", "model" => "~opus"}
      assert saved.visibility == :personal

      refute has_element?(view, "#saved-view-dialog")
      assert text(view, "#saved-view-current") =~ "Opus spend"
      refute has_element?(view, "#saved-view-modified")
    end

    test "keeps the default window explicit", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/spend")
      save_from_dialog(view, "Default")

      assert only_view(user).params == %{"window" => "week"}
    end

    test "lists what the page ignored as not saved", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/spend?bogus=1&window=day")
      view |> element("#saved-view-new") |> render_click()

      assert text(view, "#saved-view-ignored") =~ "bogus=1 · not saved"

      view |> form("#saved-view-form", %{"name" => "Day"}) |> render_submit()
      assert only_view(user).params == %{"window" => "day"}
    end

    test "a refused save keeps the dialog open with the reason", %{conn: conn, user: user} do
      {:ok, _} = SavedViews.save(user, "sessions", "Taken", %{})
      {:ok, view, _html} = live(conn, ~p"/spend")

      save_from_dialog(view, "Taken")

      assert has_element?(view, "#saved-view-dialog [data-editor-error]")
      assert length(SavedViews.list(user)) == 1
    end

    test "opens on a view, says when it is modified, reverts and updates", %{
      conn: conn,
      user: user
    } do
      {:ok, saved} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")

      assert text(view, "#saved-view-current") =~ "Month"
      assert has_element?(view, ~s(#saved-view-item-#{saved.id} a[aria-current="page"]))
      assert text(view, "#saved-view-item-#{saved.id}") =~ "current"
      refute has_element?(view, "#saved-view-modified")
      refute has_element?(view, "#saved-view-update")

      render_patch(view, ~p"/spend?window=week")
      assert has_element?(view, "#saved-view-modified")
      assert text(view, "#saved-view-current") =~ "Month"

      view |> element("#saved-view-revert") |> render_click()
      assert_patch(view, ~p"/spend?window=month")
      refute has_element?(view, "#saved-view-modified")

      render_patch(view, ~p"/spend?window=week&model=~opus")
      view |> element("#saved-view-update") |> render_click()

      assert SavedViews.get(user, saved.id).params == %{"window" => "week", "model" => "~opus"}
      refute has_element?(view, "#saved-view-modified")
    end

    test "Save as new view keeps the old one and moves to the new", %{conn: conn, user: user} do
      {:ok, _} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")
      render_patch(view, ~p"/spend?window=day")

      view |> element("#saved-view-save-as") |> render_click()
      view |> form("#saved-view-form", %{"name" => "Day"}) |> render_submit()

      assert Enum.map(SavedViews.list(user), &{&1.name, &1.params}) == [
               {"Day", %{"window" => "day"}},
               {"Month", %{"window" => "month"}}
             ]

      assert text(view, "#saved-view-current") =~ "Day"
    end

    test "Clear leaves the view", %{conn: conn, user: user} do
      {:ok, _} = SavedViews.save(user, "spend", "Opus", %{"window" => "week", "model" => "~opus"})
      {:ok, view, _html} = live(conn, ~p"/spend?model=~opus")
      assert has_element?(view, "#saved-view-current")

      render_click(view, "clear", %{})
      refute has_element?(view, "#saved-view-current")
    end

    test "renames and deletes the view it is on", %{conn: conn, user: user} do
      {:ok, saved} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")

      view |> element("#saved-view-rename") |> render_click()

      view
      |> form("#saved-view-rename-form", %{"name" => "Last 30 days"})
      |> render_submit()

      assert SavedViews.get(user, saved.id).name == "Last 30 days"
      assert text(view, "#saved-view-current") =~ "Last 30 days"

      view |> element("#saved-view-delete") |> render_click()

      assert SavedViews.list(user) == []
      refute has_element?(view, "#saved-view-current")
      assert text(view, "#saved-view-toggle") =~ "Saved views"
    end

    test "lists the reader's views of this page, each a link to its address", %{
      conn: conn,
      user: user
    } do
      {:ok, mine} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, elsewhere} = SavedViews.save(user, "waste", "Waste", %{"window" => "month"})
      {:ok, view, _html} = live(conn, ~p"/spend")

      assert has_element?(view, ~s(#saved-view-item-#{mine.id} a[href="/spend?window=month"]))
      refute has_element?(view, "#saved-view-item-#{elsewhere.id}")
    end

    test "a finance reader, without operator_manage, saves a view", %{conn: conn} do
      finance =
        user_fixture(%{
          role: "finance",
          people_read: false,
          content_read: false,
          export_content: false
        })

      {:ok, view, _html} = live(log_in_user(conn, finance), ~p"/spend?window=month")
      save_from_dialog(view, "Month")

      assert %{page: "spend", params: %{"window" => "month"}} = only_view(finance)
    end
  end

  describe "Sessions" do
    test "the page's default is left out, and a removed one stays off", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/sessions?model=~opus")
      view |> element("#saved-view-new") |> render_click()
      assert has_element?(view, "#saved-view-defaults")
      view |> form("#saved-view-form", %{"name" => "Opus"}) |> render_submit()

      assert only_view(user).params == %{"window" => "week", "model" => "~opus"}

      # The URL the filter bar writes spells the default out; it is the same view.
      {:ok, again, _html} =
        live(
          conn,
          ~p"/sessions?model=~opus&not[class][]=ixway_extraction&not[class][]=ixway_classification&not[class][]=ixway_ask&not[class][]=ixway_routing&not[class][]=ixway_qualification"
        )

      assert text(again, "#saved-view-current") =~ "Opus"

      {:ok, all, _html} = live(conn, ~p"/sessions?not[class]=")
      save_from_dialog(all, "Everything")
      assert %{params: %{"not" => %{"class" => ""}}} = SavedViews.list(user) |> hd()
    end
  end

  describe "Personal Sessions" do
    test "saves a personal view of the reader's own sessions", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/me/sessions?window=day")
      save_from_dialog(view, "Mine today")

      assert %{page: "my_sessions", params: %{"window" => "day"}} = only_view(user)
      assert text(view, "#saved-view-current") =~ "Mine today"
    end
  end

  describe "the header" do
    test "lists the reader's views across pages, on any page", %{conn: conn, user: user} do
      {:ok, spend} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, mine} = SavedViews.save(user, "my_requests", "Mine", %{"window" => "day"})
      {:ok, view, _html} = live(conn, ~p"/fleet")

      assert has_element?(view, ~s(header #saved-views-menu summary#saved-views-open))
      assert has_element?(view, ~s(#saved-views-item-#{spend.id} a[href="/spend?window=month"]))
      assert text(view, "#saved-views-item-#{spend.id}") =~ "Spend"
      assert text(view, "#saved-views-item-#{spend.id}") =~ "30d"

      assert has_element?(
               view,
               ~s(#saved-views-item-#{mine.id} a[href="/me/requests?window=day"])
             )

      assert text(view, "#saved-views-item-#{mine.id}") =~ "Personal › Requests"

      assert has_element?(view, ~s(#saved-views-all[href="/views"]))
      refute has_element?(view, "#saved-view-control")
    end

    test "says so when there are none", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/fleet")
      assert has_element?(view, "#saved-views-empty")
    end

    test "shows a view saved on this page at once", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")
      save_from_dialog(view, "Month")

      assert has_element?(view, "#saved-views-item-#{only_view(user).id}")
      refute has_element?(view, "#saved-views-empty")
    end
  end

  describe "/views" do
    test "lists, renames and deletes the reader's views", %{conn: conn, user: user} do
      {:ok, saved} = SavedViews.save(user, "spend", "Month", %{"window" => "month"})
      {:ok, view, _html} = live(conn, ~p"/views")
      assert has_element?(view, "#saved-views-open.ix-header-link[aria-current=page]")

      assert has_element?(
               view,
               ~s|.masu-row:has(#saved-views-table-row-#{saved.id}) a[data-row-link][href="/spend?window=month"]|
             )

      assert text(view, ".masu-row:has(#saved-views-table-row-#{saved.id})") =~ "Organization"

      view |> element("#saved-views-rename-#{saved.id}") |> render_click()
      view |> form("#saved-view-rename-form", %{"name" => "Thirty"}) |> render_submit()
      assert SavedViews.get(user, saved.id).name == "Thirty"
      assert text(view, ".masu-row:has(#saved-views-table-row-#{saved.id})") =~ "Thirty"

      view |> element("#saved-views-delete-#{saved.id}") |> render_click()
      assert SavedViews.list(user) == []
      assert has_element?(view, "#saved-views-none")
    end

    test "a view saved on Repetition opens Recurring work's Repeats", %{conn: conn, user: user} do
      {:ok, old} = SavedViews.save(user, "repetition", "Loops", %{"tool" => "Bash"})
      {:ok, view, _html} = live(conn, ~p"/views")

      row = ".masu-row:has(#saved-views-table-row-#{old.id})"
      assert text(view, row) =~ "Recurring work"
      refute text(view, row) =~ "Page removed"

      [href] =
        view
        |> element(row <> " a[data-row-link]")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert %URI{path: "/inference-debt", query: query} = URI.parse(href)

      assert %{"method" => "repeats", "window" => "week", "tool" => "Bash"} =
               URI.decode_query(query)
    end

    test "a view of a removed page is listed and cannot be opened", %{conn: conn, user: user} do
      {:ok, gone} = SavedViews.save(user, "retired_page", "Old", %{})
      {:ok, view, _html} = live(conn, ~p"/views")

      assert text(view, ".masu-row:has(#saved-views-table-row-#{gone.id})") =~ "Page removed"

      refute has_element?(
               view,
               ".masu-row:has(#saved-views-table-row-#{gone.id}) a[data-row-link]"
             )
    end
  end

  test "Explore's library is called Saved queries, so the two names never meet", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/explore")
    assert String.trim(text(view, "#explore-saved-queries")) == "Saved queries"
  end

  describe "another account" do
    setup do
      other = user_fixture()
      {:ok, theirs} = SavedViews.save(other, "spend", "Theirs", %{"window" => "month"})
      %{other: other, theirs: theirs}
    end

    test "never sees it in the heading, the header or /views", %{conn: conn, theirs: theirs} do
      {:ok, view, _html} = live(conn, ~p"/spend?window=month")
      refute has_element?(view, "#saved-view-current")
      refute has_element?(view, "#saved-view-item-#{theirs.id}")
      refute has_element?(view, "#saved-views-item-#{theirs.id}")

      {:ok, list, _html} = live(conn, ~p"/views")
      refute has_element?(list, ".masu-row:has(#saved-views-table-row-#{theirs.id})")
    end

    test "cannot act on it with forged event params", %{
      conn: conn,
      other: other,
      theirs: theirs
    } do
      {:ok, view, _html} = live(conn, ~p"/spend?window=week")

      for {event, params} <- [
            {"saved_view:update", %{"id" => theirs.id}},
            {"saved_view:rename", %{"view_id" => theirs.id, "name" => "Mine now"}},
            {"saved_view:delete", %{"id" => theirs.id}},
            {"saved_view:revert", %{"id" => theirs.id}},
            {"saved_view:rename_open", %{"id" => theirs.id}}
          ] do
        render_click(view, event, params)
      end

      refute has_element?(view, "#saved-view-rename-dialog")

      {:ok, list, _html} = live(conn, ~p"/views")
      render_click(list, "saved_view:rename_open", %{"id" => theirs.id})
      refute has_element?(list, "#saved-view-rename-dialog")
      render_click(list, "saved_view:rename", %{"view_id" => theirs.id, "name" => "Mine now"})
      render_click(list, "saved_view:delete", %{"id" => theirs.id})

      assert %{name: "Theirs", params: %{"window" => "month"}} = SavedViews.get(other, theirs.id)
    end

    test "a forged save stores the page's own URL, never params from the event", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, ~p"/spend?window=day")
      view |> element("#saved-view-new") |> render_click()

      render_click(view, "saved_view:save", %{
        "name" => "Forged",
        "params" => %{"window" => "all"}
      })

      assert %{params: %{"window" => "day"}} = only_view(user)
    end
  end
end
