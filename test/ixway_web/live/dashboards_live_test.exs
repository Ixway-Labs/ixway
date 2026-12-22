defmodule IxwayWeb.DashboardsLiveTest do
  @moduledoc """
  `/dashboards` and `/dashboards/:id`: index CRUD, the edit controls, a
  refused widget, who can see a shared dashboard, and the Explore action that
  adds a widget. What the widgets draw from a populated corpus is
  `IxwayWeb.DashboardsRenderTest`'s.
  """

  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.AccessGrant
  alias Ixway.Dashboards
  alias Ixway.Execution.Project
  alias Ixway.Query.Spec
  alias Ixway.Repo
  alias Ixway.SavedQueries

  @by_model %{
    "from" => "requests",
    "time_range" => %{"last" => "7d"},
    "group_by" => ["model"],
    "aggregate" => [%{"count" => true}],
    "shape" => "bar"
  }

  setup :register_and_log_in_user

  defp widget(title, extra \\ %{}),
    do: Map.merge(%{"title" => title, "spec" => @by_model, "viz" => "bar", "width" => 1}, extra)

  # Widgets run one after another, so each render_async waits for one.
  defp settle(view, left \\ 20) do
    render_async(view)
    if left > 0 and has_element?(view, "[id$=-loading]"), do: settle(view, left - 1)
  end

  defp titles(dashboard), do: Enum.map(dashboard.widgets, & &1["title"])

  describe "index" do
    test "creates, renames and deletes", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboards")
      assert has_element?(view, "#dashboards-empty a[href='/explore']")

      view |> form("#dashboard-create", %{"name" => "Cost"}) |> render_submit()
      [dash] = Dashboards.list(user)
      assert dash.name == "Cost"
      assert_redirect(view, ~p"/dashboards/#{dash.id}")

      {:ok, view, _html} = live(conn, ~p"/dashboards")
      assert has_element?(view, "#dashboard-#{dash.id}", "Cost")
      view |> element("#dashboard-#{dash.id}-rename-button") |> render_click()
      view |> form("#dashboard-#{dash.id}-rename", %{"name" => "Tokens"}) |> render_submit()
      assert has_element?(view, "#dashboard-#{dash.id}", "Tokens")
      assert Dashboards.get(user, dash.id).name == "Tokens"

      view |> element("#dashboard-#{dash.id}-delete") |> render_click()
      refute has_element?(view, "#dashboard-#{dash.id}")
      assert has_element?(view, "#dashboards-empty")
      assert Dashboards.get(user, dash.id) == nil
    end

    test "a duplicate name is refused with a message", %{conn: conn, user: user} do
      {:ok, _} = Dashboards.create(user, %{"name" => "Cost"})
      {:ok, view, _html} = live(conn, ~p"/dashboards")
      view |> form("#dashboard-create", %{"name" => "Cost"}) |> render_submit()
      assert render(view) =~ "not already used"
      assert length(Dashboards.list(user)) == 1
    end
  end

  describe "view" do
    test "an empty dashboard says so and points at Explore", %{conn: conn, user: user} do
      {:ok, dash} = Dashboards.create(user, %{"name" => "Empty"})
      {:ok, view, _html} = live(conn, ~p"/dashboards/#{dash.id}")
      assert has_element?(view, "#dashboard-empty a[href='/explore']")
    end

    test "each widget runs in place and a refused one shows its problem, not data",
         %{conn: conn, user: user} do
      {:ok, spec} = Spec.parse(@by_model)
      {:ok, saved} = SavedQueries.save(user, "Gone soon", spec)

      {:ok, dash} =
        Dashboards.create(user, %{
          "name" => "Mixed",
          "widgets" => [widget("Fine"), %{"title" => "Gone", "saved_query_id" => saved.id}]
        })

      :ok = SavedQueries.delete(user, saved.id)
      [fine, gone] = dash.widgets

      {:ok, view, _html} = live(conn, ~p"/dashboards/#{dash.id}")
      settle(view)

      assert has_element?(view, "#widget-#{fine["id"]}-viz")
      assert_no_page_diff(view)
      assert has_element?(view, "#widget-#{fine["id"]}-disclosure", "requests")
      assert has_element?(view, "#widget-#{gone["id"]}-refused", "not available")
      refute has_element?(view, "#widget-#{gone["id"]}-viz")
      refute has_element?(view, "#widget-#{gone["id"]}-disclosure")
    end

    test "a shared dashboard is invisible to a user who cannot run its widgets",
         %{user: user} do
      {:ok, dash} =
        Dashboards.create(user, %{
          "name" => "Org",
          "visibility" => "shared",
          "widgets" => [widget("Models")]
        })

      stranger = user_fixture(%{role: "member"})
      member = user_fixture(%{role: "member", people_read: false, content_read: false})

      Repo.insert!(
        AccessGrant.changeset(%AccessGrant{}, %{
          user_id: member.id,
          project_id: Project.default_id(),
          role: "member"
        })
      )

      {:ok, view, _html} = live(log_in_user(build_conn(), stranger), ~p"/dashboards")
      refute has_element?(view, "#dashboard-#{dash.id}")

      assert {:error, {:live_redirect, %{to: "/dashboards"}}} =
               live(log_in_user(build_conn(), stranger), ~p"/dashboards/#{dash.id}")

      {:ok, view, _html} = live(log_in_user(build_conn(), member), ~p"/dashboards")
      assert has_element?(view, "#dashboard-#{dash.id}", "Org")
      refute has_element?(view, "#dashboard-#{dash.id}-delete")
    end
  end

  describe "editing" do
    setup %{user: user} do
      {:ok, dash} =
        Dashboards.create(user, %{
          "name" => "Board",
          "widgets" => [widget("A"), widget("B"), widget("C")]
        })

      %{dash: dash, ids: Enum.map(dash.widgets, & &1["id"])}
    end

    test "reorders, resizes, retitles and removes", %{
      conn: conn,
      user: user,
      dash: dash,
      ids: ids
    } do
      [a, b, c] = ids
      {:ok, view, _html} = live(conn, ~p"/dashboards/#{dash.id}")
      refute has_element?(view, "#widget-#{a}-edit")
      view |> element("#dashboard-edit") |> render_click()

      assert has_element?(view, "#widget-#{a}-up[disabled]")
      view |> element("#widget-#{b}-up") |> render_click()
      assert titles(Dashboards.get(user, dash.id)) == ["B", "A", "C"]

      view |> element("#widget-#{b}-down") |> render_click()
      assert titles(Dashboards.get(user, dash.id)) == ["A", "B", "C"]

      view |> element("#widget-#{c}-width-3") |> render_click()
      assert has_element?(view, "#widget-#{c}.md\\:col-span-3")
      assert Enum.map(Dashboards.get(user, dash.id).widgets, & &1["width"]) == [1, 1, 3]

      view |> form("#widget-#{a}-title-form", %{"title" => "Renamed"}) |> render_submit()
      assert has_element?(view, "#widget-#{a}", "Renamed")

      view |> element("#widget-#{b}-remove") |> render_click()
      refute has_element?(view, "#widget-#{b}")
      assert titles(Dashboards.get(user, dash.id)) == ["Renamed", "C"]
    end

    test "sets the dashboard personal or shared and renames it", %{
      conn: conn,
      user: user,
      dash: dash
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboards/#{dash.id}")
      view |> element("#dashboard-edit") |> render_click()

      view |> form("#dashboard-visibility", %{"visibility" => "shared"}) |> render_change()
      assert Dashboards.get(user, dash.id).visibility == :shared

      view |> form("#dashboard-rename", %{"name" => "Board 2"}) |> render_submit()
      assert Dashboards.get(user, dash.id).name == "Board 2"
    end

    test "another user cannot edit my dashboard", %{user: user, dash: dash, ids: [a | _]} do
      {:ok, shared} = Dashboards.update(user, dash.id, %{"visibility" => "shared"})
      member = user_fixture(%{role: "member", people_read: false, content_read: false})

      Repo.insert!(
        AccessGrant.changeset(%AccessGrant{}, %{
          user_id: member.id,
          project_id: Project.default_id(),
          role: "member"
        })
      )

      {:ok, view, _html} = live(log_in_user(build_conn(), member), ~p"/dashboards/#{shared.id}")
      refute has_element?(view, "#dashboard-edit")

      # The controls are absent; an event sent anyway is refused by the context.
      render_click(view, "remove", %{"id" => a})
      render_click(view, "width", %{"id" => a, "width" => "3"})
      render_click(view, "toggle_edit", %{})
      assert render(view) =~ "Only the owner"
      refute has_element?(view, "#widget-#{a}-edit")

      kept = Dashboards.get(user, dash.id)
      assert titles(kept) == ["A", "B", "C"]
      assert Enum.all?(kept.widgets, &(&1["width"] == 1))
    end
  end

  describe "Add to dashboard from Explore" do
    @question "requests since:7d | stats count() by model"

    defp run_question(view),
      do: view |> form("#explore-text-form", %{"text" => @question}) |> render_submit()

    test "creates a dashboard from the result, then adds to an existing one",
         %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/explore")
      refute has_element?(view, "#explore-add-dashboard")
      assert has_element?(view, "a[href='/dashboards']", "Dashboards")

      run_question(view)

      view
      |> form("#explore-add-dashboard", %{"dashboard" => "", "new_name" => "Models"})
      |> render_submit()

      [dash] = Dashboards.list(user)
      assert dash.name == "Models"

      assert [%{"spec" => %{"from" => "requests", "group_by" => ["model"]}, "viz" => "auto"}] =
               dash.widgets

      run_question(view)
      view |> form("#explore-add-dashboard", %{"dashboard" => dash.id}) |> render_submit()
      assert length(Dashboards.get(user, dash.id).widgets) == 2
    end

    test "a new dashboard without a name is refused", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/explore")
      run_question(view)

      view
      |> form("#explore-add-dashboard", %{"dashboard" => "", "new_name" => ""})
      |> render_submit()

      assert Dashboards.list(user) == []
      assert render(view) =~ "needs a name"
    end

    test "someone else's dashboard is not offered and cannot be written", %{
      conn: conn,
      user: user
    } do
      other = user_fixture()
      {:ok, theirs} = Dashboards.create(other, %{"name" => "Theirs"})
      {:ok, view, _html} = live(conn, ~p"/explore")
      run_question(view)
      refute has_element?(view, "#explore-add-dashboard-target option[value='#{theirs.id}']")
      assert Dashboards.list(user) == []
      assert Dashboards.get(other, theirs.id).widgets == []
    end
  end
end
