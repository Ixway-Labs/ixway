defmodule IxwayWeb.SystemOneCampaignComponentTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Ixway.SystemOneCampaignFixtures
  alias Ixway.Routing.Intelligence.{Campaigns, Worker}
  setup :register_and_log_in_user

  test "operator starts shadow, freezes and labels evidence, sees a refused promotion, then stops and archives",
       %{conn: conn} do
    ctx = setup_campaign()
    Campaigns.transition(ctx.campaign.id, "stopped", 1, nil)
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=experiments")

    view
    |> form("#system-one-campaign-form",
      campaign: %{intent: ctx.intent.name, profile: "judge", purpose: "answer"}
    )
    |> render_submit()

    assert has_element?(view, "#system-one-campaign-report h3", "Shadow comparison")
    assert has_element?(view, "#system-one-campaigns", "Shadow comparison")
    refute has_element?(view, "#system-one-arm-table td", "treatment")
    assert has_element?(view, "#system-one-arm-table td", "Treatment (System One)")
    [campaign | _] = Campaigns.list()
    row = request(%{ctx | campaign: campaign}, "ui-label")
    {:ok, [judgment]} = Worker.evaluate(row.id, ctx.intent.name)
    view |> element("button[phx-click=freeze_recent]") |> render_click()
    assert has_element?(view, "button[phx-click=inspect_dataset]")
    view |> element("button[phx-click=inspect_dataset]") |> render_click()

    view
    |> form("#system-one-label-form",
      label: %{
        judgment_id: judgment.id,
        question: "adequacy.escalate",
        value: "1",
        source: "human",
        evidence_ref: "review/fixture"
      }
    )
    |> render_submit()

    assert render(view) =~ "Label recorded"

    view
    |> element("button[phx-click=transition_campaign][phx-value-phase=canary]")
    |> render_click()

    assert render(view) =~ "Transition refused"

    view
    |> element("button[phx-click=transition_campaign][phx-value-phase=stopped]")
    |> render_click()

    assert has_element?(view, "button[phx-click=archive_campaign]")
    view |> element("button[phx-click=archive_campaign]") |> render_click()
    assert render(view) =~ "Audit records and labels are retained"
  end

  test "endpoint checks make no calls until the explicit paid action", %{conn: conn} do
    setup_campaign()
    {:ok, view, _} = live(conn, ~p"/configure/routing?tab=judges")
    refute_receive {:system_one_call, _, _}
    view |> element("button[phx-click=probe_judge][phx-value-name=judge]") |> render_click()
    render_async(view)
    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}
    assert has_element?(view, "#system-one-probe", "contract_passed")
    # The finished probe reloads the evidence, itself in the background.
    render_async(view)
    assert has_element?(view, "#system-one-evidence-table", "Synthetic probe")
  end
end
