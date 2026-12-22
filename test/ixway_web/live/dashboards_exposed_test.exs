defmodule IxwayWeb.DashboardsExposedTest do
  @moduledoc """
  Custom dashboards are kept but not offered (`IxwayWeb.Dashboards`): with the
  switch off nothing links to them, and a typed address still opens them.
  """
  # Not async: the switch is application env.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  setup do
    Application.put_env(:ixway, :dashboards_exposed, false)
    on_exit(fn -> Application.put_env(:ixway, :dashboards_exposed, true) end)
  end

  test "nothing links to dashboards while they are not offered", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/explore")

    refute has_element?(view, "#dashboards-open")
    refute has_element?(view, "#explore-add-dashboard")
    refute html =~ ~s(href="/dashboards")
    refute "Dashboards" in palette_names(view)

    assert {:ok, _index, _html} = live(conn, ~p"/dashboards")
  end

  test "enabled dashboards are in Saved views", %{conn: conn} do
    Application.put_env(:ixway, :dashboards_exposed, true)
    {:ok, view, _html} = live(conn, ~p"/explore")
    assert has_element?(view, "#saved-views-menu a[href='/dashboards']", "Dashboards")
    refute has_element?(view, "#top-bar > a[href='/dashboards']")
    assert Enum.count(palette_names(view), &(&1 == "Dashboards")) == 1
  end

  defp palette_names(view) do
    view |> Jumon.Test.actions(id: "platform-commands") |> Enum.map(& &1["name"])
  end
end
