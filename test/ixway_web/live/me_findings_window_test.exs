defmodule IxwayWeb.MeFindingsWindowTest do
  @moduledoc """
  Personal › Findings' window: 7d by default, the Personal presets, and a
  preset reaching past the thirty retained days read as the default.
  """
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ixway.{Access, Efficiency, EfficiencyFixtures, Repo}
  alias Ixway.Accounts.AccessGrant
  alias Ixway.Operator.{Settings, SettingsCache}

  setup %{conn: conn} do
    key = "insights.individual_narratives"
    cached = :ets.lookup(SettingsCache.table(), key)

    on_exit(fn ->
      :ets.delete(SettingsCache.table(), key)
      Enum.each(cached, &:ets.insert(SettingsCache.table(), &1))
    end)

    {:ok, _} = Settings.put(key, true)
    project = Ixway.MyUsageFixtures.project()

    user =
      Ixway.AccountsFixtures.user_fixture(%{
        role: "member",
        people_read: false,
        content_read: false
      })

    Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: "member"})

    # My one finding, last seen three days ago: inside 7d, outside 24h.
    corpus =
      EfficiencyFixtures.seed(
        project: project,
        caller: Access.scope(user),
        since: DateTime.add(DateTime.utc_now(), -3, :day)
      )

    owner =
      Access.scope(
        Ixway.AccountsFixtures.user_fixture(%{
          role: "owner",
          people_read: true,
          content_read: true
        })
      )

    {:ok, _} = Efficiency.analyze(owner, project.id, since: corpus.since, until: corpus.until)
    %{conn: log_in_user(conn, user)}
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    _ = render_async(view, 6_000)
    view
  end

  test "with no window the page reads 7d, as before", %{conn: conn} do
    view = open(conn, ~p"/me/findings")
    assert has_element?(view, "p.page-scope", "7d · mine")
    assert has_element?(view, "p.page-scope", "1 finding")
    assert has_element?(view, "#filter-window-week[checked]")
    assert has_element?(view, "#findings-stat-findings", "1")
  end

  test "a preset writes the window to the URL and narrows the findings", %{conn: conn} do
    view = open(conn, ~p"/me/findings")

    view
    |> form("#filters")
    |> render_change(%{"_target" => ["window"], "window" => "day"})

    assert_patch(view, ~p"/me/findings?window=day")
    _ = render_async(view, 6_000)
    assert has_element?(view, "p.page-scope", "24h · mine")
    assert has_element?(view, "#me-findings-empty", "No findings in this window")
  end

  test "an unreadable window reads 7d; one past the retained days reads those 30d", %{conn: conn} do
    for {window, shown, preset} <- [
          {"fortnight", "7d", "week"},
          {"quarter", "30d", "month"},
          {"all", "30d", "month"}
        ] do
      view = open(conn, ~p"/me/findings?window=#{window}")
      assert has_element?(view, "p.page-scope", "#{shown} · mine")
      assert has_element?(view, "#filter-window-#{preset}[checked]")
      refute has_element?(view, "#filter-window-#{window}")
      assert has_element?(view, "#findings-stat-findings", "1")
    end
  end
end
