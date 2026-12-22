defmodule IxwayWeb.BillingLiveTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.BillingFixtures
  alias Ixway.Billing.{Authority, Governance}
  alias Ixway.Economics.Tariffs
  alias Ixway.Gateway.BillingPolicy
  setup :register_and_log_in_user
  setup :setup_authority

  test "financial access and approval buttons follow deployment grants", %{conn: conn, user: user} do
    scope = BillingPolicy.scope(nil)
    Application.put_env(:ixway, Authority, mode: :hosted)
    {:ok, denied, _} = live(conn, ~p"/billing")
    assert has_element?(denied, "#billing-no-access")
    actor = Authority.user(user.id)

    Application.put_env(:ixway, Authority,
      mode: :hosted,
      grants: %{scope => %{actor => ~w(view propose customer_approve)}}
    )

    {:ok, doc} = Governance.propose(scope, "tariff", tariff("3"), actor)
    {:ok, view, _} = live(conn, ~p"/billing")
    refute has_element?(view, "#billing-proposal")
    refute has_element?(view, "button[phx-value-action=platform_approve]")
    view |> element("button[phx-click=inspect][phx-value-id='#{doc.id}']") |> render_click()
    assert has_element?(view, "#billing-selected", doc.revision)
    view |> element("button[phx-value-action=customer_approve]") |> render_click()
    assert has_element?(view, "#billing-selected", "customer_approve")
    Application.put_env(:ixway, Authority, mode: :hosted)

    assert render_click(view, "transition", %{
             "id" => doc.id,
             "action" => "platform_approve",
             "revision" => doc.revision
           }) =~ "forbidden"
  end

  test "Price approvals lists an earlier release's documents read-only and proposes nothing",
       %{conn: conn} do
    agreement = agreement()
    settle()
    settle(model: "expensive")
    settle(role: "routing")

    routes = %{
      Tariffs.key(%{backend: "billing-cloud", model: "economical"}) => "6",
      Tariffs.key(%{backend: "billing-cloud", model: "expensive"}) => "60"
    }

    statement = statement(agreement, statement_params(agreement, routes))
    {:ok, view, html} = live(conn, ~p"/billing")

    assert html =~ "Price approvals"
    refute html =~ "Financial reviews"
    refute has_element?(view, "#billing-proposal")
    refute has_element?(view, "#billing-preview")

    # The agreement can be retired; the active statement is final.
    assert has_element?(
             view,
             "button[phx-value-id='#{agreement.id}'][phx-value-action=retire]"
           )

    refute has_element?(view, "button[phx-value-id='#{statement.id}'][phx-value-action]")

    view |> element("button[phx-click=inspect][phx-value-id='#{statement.id}']") |> render_click()
    assert has_element?(view, "#billing-selected", ~s("reconciliation_status": "current"))
  end

  test "a retired kind recorded as a proposal offers only retire", %{conn: conn} do
    scope = BillingPolicy.scope(nil)
    agreement = agreement(scope)

    proposed =
      recorded(
        scope,
        "agreement",
        "2101-01-01T00:00:00Z/2101-04-01T00:00:00Z",
        agreement.body,
        "proposed"
      )

    {:ok, view, _} = live(conn, ~p"/billing")
    assert has_element?(view, "button[phx-value-id='#{proposed.id}'][phx-value-action=retire]")

    refute has_element?(
             view,
             "button[phx-value-id='#{proposed.id}'][phx-value-action=customer_approve]"
           )

    assert render_click(view, "transition", %{
             "id" => proposed.id,
             "action" => "customer_approve",
             "revision" => proposed.revision
           }) =~ "retired_document_kind"
  end
end
