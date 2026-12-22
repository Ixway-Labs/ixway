defmodule IxwayWeb.RouteInspectorLiveTest do
  # Gateway › Routing › Activity: how each route is priced, moved out
  # of Settings › Model Pricing. It shows rates, spend and savings, so it admits a
  # reader of organization spend or a holder of the pricing capability, and
  # nobody else.
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.AccountsFixtures

  @path "/routing"
  @inspector "/routing#route-inspector"
  @entry ~s(#nav-sidebar a[href="/routing"])

  defp signed_in(conn, attrs) do
    user = user_fixture(attrs)
    log_in_user(conn, user)
  end

  test "Finance sees the entry under Gateway and opens the page", %{conn: conn} do
    conn = signed_in(conn, %{role: "finance"})
    {:ok, view, _} = live(conn, @path)

    render_click(view, "toggle")
    refute has_element?(view, "#routing-decisions")
    assert has_element?(view, "#route-inspector")
    assert has_element?(view, @entry <> ".menu-active", "Routing")
  end

  test "an owner reading organization spend opens it", %{conn: conn} do
    conn = signed_in(conn, %{role: "owner", people_read: false, content_read: false})
    {:ok, view, _} = live(conn, @path)
    assert has_element?(view, "#route-inspector")
  end

  test "a member without spend or pricing access is refused and offered no entry",
       %{conn: conn} do
    conn = signed_in(conn, %{role: "member", people_read: false, content_read: false})

    assert {:error, {_kind, %{to: to}}} = live(conn, @path)
    refute to =~ "route-inspector"

    {:ok, view, _} = live(conn, "/me")
    refute has_element?(view, @entry)
  end

  test "the old Configure address opens the page", %{conn: conn} do
    conn = signed_in(conn, %{role: "finance"})

    assert redirected_to(get(conn, "/gateway/route-inspector")) == @inspector
    assert IxwayWeb.Filters.via(%{"via" => "route_inspector"}) == :routing

    assert {:error, {:live_redirect, %{to: @inspector}}} =
             live(conn, "/configure/pricing?tab=inspector")

    {:ok, view, _} = live(conn, "/configure/pricing")
    refute has_element?(view, "#settings-tab-inspector")
    assert has_element?(view, "#pricing-prices")
  end
end
