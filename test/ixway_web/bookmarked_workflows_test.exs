defmodule IxwayWeb.BookmarkedWorkflowsTest do
  use IxwayWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ixway.BillingFixtures
  alias Ixway.Billing.{Authority, Governance}
  alias Ixway.Gateway.BillingPolicy

  setup :register_and_log_in_user

  test "the tail bookmark opens the live Requests view", %{conn: conn} do
    assert redirected_to(get(conn, "/tail")) == "/requests?mode=live"
    {:ok, view, _html} = live(conn, "/requests?mode=live")
    assert has_element?(view, ~s(#requests-mode-live[aria-current="true"]))
  end

  test "project reporting has a discoverable entry point", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/me")
    assert has_element?(view, ~s(#nav-sidebar a[href="/workspace"]), "Workspace")
    refute has_element?(view, ~s(main a[href="/workspace"]))
    {:ok, landing, _html} = live(conn, "/workspace")
    refute has_element?(landing, "#archived-banner")
  end

  # ADR-0303: Price approvals is linked from Pricing only where it has
  # something to show, but the bookmarked address always opens.
  describe "Price approvals" do
    setup :setup_authority

    test "is linked from Pricing once the installation holds a document", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/configure/pricing")
      refute has_element?(view, ~s(a[href="/billing"]))

      {:ok, _doc} =
        Governance.propose(BillingPolicy.scope(nil), "tariff", tariff("3"), "user:owner")

      {:ok, view, _html} = live(conn, "/configure/pricing")
      assert has_element?(view, ~s(a[href="/billing"]), "Price approvals")

      {:ok, landing, html} = live(conn, "/billing")
      assert html =~ "Price approvals"
      refute has_element?(landing, "#archived-banner")
    end

    test "is linked from Pricing in hosted mode", %{conn: conn} do
      Application.put_env(:ixway, Authority, mode: :hosted)
      {:ok, view, _html} = live(conn, "/configure/pricing")
      assert has_element?(view, ~s(a[href="/billing"]), "Price approvals")
    end
  end
end
