defmodule IxwayWeb.PlatformUsageTest do
  use IxwayWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Ixway.{Access, PlatformAnalytics}
  alias Ixway.Accounts.{AccessAudit, Scope}
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.PlatformAnalytics.{Buffer, Policy, Rollup}
  import Ecto.Query

  setup :register_and_log_in_owner

  setup do
    Buffer.reset()
    Settings.put("analytics.local_enabled", false)
    Settings.put("analytics.maintainer_enabled", false)

    on_exit(fn ->
      Buffer.reset()
      Enum.each(Policy.keys(), &SettingsCache.delete/1)
    end)

    :ok
  end

  test "the deployment report starts with both default controls enabled", %{conn: conn} do
    for key <- ~w(analytics.local_enabled analytics.maintainer_enabled) do
      assert {:ok, _} = Settings.reset(key)
    end

    {:ok, view, _} = live(conn, "/configure/data")
    assert has_element?(view, "#platform-usage-status", "Local collection: On")
    assert has_element?(view, "#platform-usage-status", "Maintainer sharing: On")
    assert has_element?(view, "#main-content[data-analytics-enabled='true']")
  end

  test "only finite page labels are ingested; rejected content is not logged", %{conn: conn} do
    Settings.put("analytics.local_enabled", true)
    conn = post(conn, "/platform-usage/events", %{feature: "explore"})
    assert response(conn, 204) == ""
    Buffer.flush()
    assert [%{feature: "explore", count: 1}] = Ixway.Repo.all(Rollup)

    log =
      ExUnit.CaptureLog.capture_log([level: :debug], fn ->
        assert conn
               |> recycle()
               |> post("/platform-usage/events", %{
                 feature: "explore",
                 query: "private-qualification-body"
               })
               |> response(422)
      end)

    refute log =~ "private-qualification-body"

    assert conn
           |> recycle()
           |> post("/platform-usage/events", %{feature: "configuration_save"})
           |> response(422)
  end

  test "a member cannot forge an administrative feature", %{conn: conn} do
    member = Ixway.AccountsFixtures.user_fixture(%{role: "member"})
    conn = log_in_user(conn, member)
    Settings.put("analytics.local_enabled", true)
    assert conn |> post("/platform-usage/events", %{feature: "cfg_data"}) |> response(422)
    Buffer.flush()
    assert Ixway.Repo.all(Rollup) == []
  end

  test "a finance reader's authorized Spend visit is measured without requiring content disclosure",
       %{conn: conn} do
    user =
      Ixway.AccountsFixtures.user_fixture(%{
        role: "finance",
        people_read: false,
        content_read: false
      })

    conn = log_in_user(conn, user)
    Settings.put("analytics.local_enabled", true)
    refute IxwayWeb.AccessPolicy.full_dashboard?(Scope.for_user(user))
    assert conn |> post("/platform-usage/events", %{feature: "spend"}) |> response(204) == ""
    Buffer.flush()
    assert [%{feature: "spend", count: 1}] = Ixway.Repo.all(Rollup)
  end

  test "an account can exclude future activity without privileged reauthentication", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _} = live(conn, "/users/settings")
    view |> form("#usage-preference-form", usage: %{opt_out: true}) |> render_submit()
    refute Ixway.Repo.reload!(user).usage_analytics_opt_out

    assert has_element?(
             view,
             "#usage-exclusion-dialog a[href='/docs/data-and-privacy#usage-examples']"
           )

    view |> element("#usage-exclusion-dialog-cancel") |> render_click()
    refute has_element?(view, "#usage-exclusion-dialog")
    refute Ixway.Repo.reload!(user).usage_analytics_opt_out
    view |> form("#usage-preference-form", usage: %{opt_out: true}) |> render_submit()
    view |> element("#confirm-usage-exclusion") |> render_click()
    assert Ixway.Repo.reload!(user).usage_analytics_opt_out
    assert has_element?(view, "#usage-preference-form input[name='usage[opt_out]'][checked]")
    Settings.put("analytics.local_enabled", true)
    assert :disabled = PlatformAnalytics.record(Scope.for_user(user), "explore", "view")
    view |> form("#usage-preference-form", usage: %{opt_out: false}) |> render_submit()
    refute Ixway.Repo.reload!(user).usage_analytics_opt_out
    refute has_element?(view, "#usage-exclusion-dialog")
  end

  test "privacy settings and the report preserve the ordinary review convention", %{
    conn: conn,
    scope: scope
  } do
    {:ok, view, _} = live(conn, "/configure/data")
    assert has_element?(view, "#platform-usage-status", "Local collection: Off")
    assert has_element?(view, "#setting-analytics-local_enabled")
    view |> element("#platform-usage-refresh") |> render_click()
    assert has_element?(view, "#platform-usage-empty")

    render_change(view, "stage_setting", %{
      "setting" => %{
        "key" => "analytics.local_enabled",
        "value" => "true",
        "revision" => to_string(Settings.revision("analytics.local_enabled"))
      }
    })

    view |> element("#review-bar-save") |> render_click()
    assert {:ok, %{entries: entries}} = Access.audit_log(scope, action: :configuration_save)

    assert Enum.any?(
             entries,
             &(&1.target.id == "configure/data" and
                 &1.metadata["reason"] == "save reviewed changes")
           )
  end

  test "audit filters and inspectable details expose the recorded resource", %{
    conn: conn,
    scope: scope
  } do
    {:ok, row} =
      Access.audit(scope, :audit_browser, "resource-reference", :allowed, %{
        reason: "qualification"
      })

    {:ok, view, _} = live(conn, "/configure/access?tab=audit")
    view |> element("#audit-filters") |> render_change(%{audit: %{action: "audit_browser"}})
    assert has_element?(view, "#access-audit-log", "resource-reference")
    refute has_element?(view, "#access-audit-more")
    view |> element("#audit-#{row.id}-open") |> render_click()
    assert has_element?(view, "#audit-entry-metadata", "qualification")
  end

  test "workflow completion counts cancellations in the terminal attempt denominator", %{
    conn: conn,
    scope: scope
  } do
    Settings.put("analytics.local_enabled", true)

    for outcome <-
          List.duplicate("success", 5) ++
            List.duplicate("failed", 3) ++ List.duplicate("cancelled", 2) do
      PlatformAnalytics.record(scope, "configuration_save", outcome, 500)
    end

    Buffer.flush()
    {:ok, view, _} = live(conn, "/configure/data")
    assert has_element?(view, "#platform-workflows", "50.0%")
    refute has_element?(view, "#platform-workflows", "62.5%")
  end

  test "audit export requires separate export disclosure and returns a bounded page", %{
    conn: conn,
    user: user
  } do
    owner = Ixway.Repo.update!(Ecto.Changeset.change(user, export_aggregate: false))
    conn = log_in_user(conn, owner)
    assert conn |> get("/configure/access/audit.json") |> json_response(403)
    owner = Ixway.Repo.update!(Ecto.Changeset.change(owner, export_aggregate: true))
    conn = conn |> recycle() |> log_in_user(owner)
    Access.audit(Scope.for_user(owner), :audit_export_fixture, "fixture", :allowed)

    page =
      conn
      |> get("/configure/access/audit.json", action: "audit_export_fixture")
      |> json_response(200)

    assert [%{"action" => "audit_export_fixture", "target" => %{"id" => "fixture"}}] =
             page["entries"]

    assert page["next"] == nil
    assert Ixway.Repo.exists?(from a in AccessAudit, where: a.action == "audit_export")
  end
end
