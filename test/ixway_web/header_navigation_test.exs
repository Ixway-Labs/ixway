defmodule IxwayWeb.HeaderNavigationTest do
  use IxwayWeb.ConnCase, async: false

  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Observe.Overview

  test "real pages retain command search and the announcement trigger", %{conn: conn} do
    :ok = Overview.reconcile()
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(conn, user)

    for path <- ["/explore", "/configure/access", "/efficiency"] do
      {:ok, view, _} = live(conn, path)
      render_async(view, 5_000)
      assert has_element?(view, "#platform-commands")
      assert has_element?(view, "#product-news-open .hero-bell-solid")
      assert Tayori.Test.unread(view) == 3
      view |> element("#product-news-open") |> render_click()
      assert has_element?(view, "#product-news-open[aria-expanded=true]")
    end
  end

  test "Docs and Explore identify their current pages in the header", %{conn: conn} do
    conn = log_in_user(conn, user_fixture(%{role: "owner"}))

    for path <- ["/docs", "/docs/routing-profiles", "/explore", "/users/settings"] do
      {:ok, view, _} = live(conn, path)

      current =
        case path do
          "/explore" -> "explore-open"
          "/users/settings" -> "nav-account-row"
          _ -> "docs-open"
        end

      assert has_element?(view, "#top-bar ##{current}[aria-current=page]")
      assert has_element?(view, "#search-ask-open", "Search / Ask")
      refute has_element?(view, "#ask-about-this, #ask-drawer-open")
    end
  end

  test "Search / Ask offers a composed question alongside navigation", %{conn: conn} do
    {:ok, view, _} = live(log_in_user(conn, user_fixture(%{role: "owner"})), "/gateway")
    actions = Jumon.Test.actions(view, id: "platform-commands")
    assert Enum.any?(actions, &(&1["name"] == "Ask about this page"))
    results = Jumon.Test.search(view, "Routing", id: "platform-commands")
    assert Enum.any?(results, &(&1["name"] == "Routing"))
    assert Enum.any?(results, &(&1["name"] == "Ask: Routing"))
  end

  test "search indexes each visible settings tab, including default tabs", %{conn: conn} do
    {:ok, owner, _} = live(log_in_user(conn, user_fixture(%{role: "owner"})), "/me")

    assert "/routing" in palette_paths(owner, "Routing Activity")
    assert "/fleet" in palette_paths(owner, "Providers")
    assert "/configure" in palette_paths(owner, "Settings")

    for area <- IxwayWeb.Configure.areas(), tab <- area.tabs do
      path = IxwayWeb.Configure.area_path(area.slug) <> "?tab=" <> tab.id
      assert path in palette_paths(owner, tab.label), path
    end

    {:ok, finance, _} = live(log_in_user(conn, user_fixture(%{role: "finance"})), "/me")
    assert "/configure/pricing?tab=baseline" in palette_paths(finance, "Baseline")
    refute "/configure/access?tab=permissions" in palette_paths(finance, "Permissions")
  end

  test "the selected sidebar mode is an inert pressed button", %{conn: conn} do
    user = user_fixture(%{role: "owner"})

    for {mode, other} <- [{"all", "space"}, {"space", "all"}] do
      {:ok, user} = Ixway.Accounts.set_sidebar_mode(user, mode)
      {:ok, view, _} = live(log_in_user(conn, user), "/explore")
      assert has_element?(view, "#sidebar-mode-#{mode}[type=button][aria-pressed=true]")
      assert has_element?(view, "#sidebar-mode-#{other}[type=submit][aria-pressed=false]")
    end
  end
end
