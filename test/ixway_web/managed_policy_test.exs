defmodule IxwayWeb.ManagedPolicyTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.OIDCFixtures
  import Phoenix.LiveViewTest
  alias Ixway.Accounts.Scope
  alias Ixway.{Automation, Repo}
  alias Ixway.Management.Navigation
  alias Ixway.Operator.{Operations, Setting}

  setup %{conn: conn} do
    {_, owner, binding} = external_user_fixture()
    {token, authenticated} = external_session_fixture(binding)
    previous = Application.get_env(:ixway, Navigation)
    on_exit(fn -> Application.put_env(:ixway, Navigation, previous) end)

    Application.put_env(:ixway, Navigation,
      origin: "https://portal.example.invalid",
      url: "https://portal.example.invalid/orgs/one"
    )

    %{
      conn: init_test_session(conn, %{user_token: token}),
      owner: owner,
      scope: Scope.for_user(authenticated)
    }
  end

  test "managed access UI describes external ownership and offers only the fixed portal link",
       f do
    {:ok, view, _} = live(f.conn, "/configure/access")
    assert has_element?(view, "#access-external-management")
    refute has_element?(view, "#access-invite")

    assert has_element?(
             view,
             "#nav-management-portal[href='https://portal.example.invalid/orgs/one'][rel='noreferrer'][referrerpolicy='no-referrer']"
           )

    view |> element("#access-edit-user-#{f.owner.id}") |> render_click()

    assert has_element?(
             view,
             "#account-update-#{f.owner.id} input[name='account[role]'][disabled]"
           )
  end

  test "an invalid portal configuration is never rendered", f do
    Application.put_env(:ixway, Navigation,
      origin: "https://portal.example.invalid",
      url: "https://attacker.invalid/"
    )

    {:ok, view, _} = live(f.conn, "/configure/access")
    refute has_element?(view, "#nav-management-portal")
  end

  test "the named admin API exposes managed metadata and refuses raw forged setting writes", f do
    attrs = %{
      name: "managed-policy",
      actions: ~w(operator_read operator_manage secret_manage maintenance_run),
      project_ids: [],
      global: true,
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    }

    {:ok, _, token} = Automation.create(f.scope, attrs)
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> token)

    catalogue = conn |> get("/api/admin/settings") |> json_response(200)
    setting = Enum.find(catalogue["data"], &(&1["key"] == "gateway.max_body_bytes"))
    assert setting["management_owner"] == "deployment"
    assert setting["managed_locked"] == true

    response =
      conn
      |> put("/api/admin/settings/gateway.max_body_bytes", %{value: 1000, revision: 0})
      |> json_response(403)

    assert response["error"]["type"] == "managed_setting"
    refute Repo.get(Setting, "gateway.max_body_bytes")

    response =
      conn
      |> post("/api/admin/operations", %{
        kind: "rollups_rebuild",
        params: %{confirmation: "rollups_rebuild"}
      })
      |> json_response(403)

    assert response["error"]["type"] == "managed_operation"
  end

  test "a legacy environment admin bearer does not bypass managed directory authority" do
    old = Application.get_env(:ixway, :admin_api_token)
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, old) end)
    Application.put_env(:ixway, :admin_api_token, "managed-legacy-sentinel")
    conn = put_req_header(build_conn(), "authorization", "Bearer managed-legacy-sentinel")
    assert conn |> get("/api/admin/settings") |> response(401)
  end

  test "managed registration offers the external path and hides local admission" do
    {:ok, view, _} = live(build_conn(), "/users/register")
    assert has_element?(view, "#registration-external-management")
    refute has_element?(view, "#registration_form")
  end

  test "managed setting controls are disabled and forged events still refuse writes", f do
    {:ok, view, _} = live(f.conn, "/configure/instance?tab=system")
    assert has_element?(view, "#setting-gateway-max_body_bytes .ix-tag", "managed by your host")
    assert has_element?(view, "#value-gateway-max_body_bytes[disabled]")
    assert has_element?(view, "#blocked-gateway-max_body_bytes", "Managed by your host")

    render_submit(view, "stage_setting", %{
      "setting" => %{"key" => "gateway.max_body_bytes", "value" => "1000", "revision" => "0"}
    })

    view |> element("#review-bar-save") |> render_click()

    assert has_element?(
             view,
             "#review-refused-gateway-max_body_bytes",
             "managed by the deployment operator"
           )

    refute Repo.get(Setting, "gateway.max_body_bytes")
  end

  test "deployment maintenance is visibly locked and forged events cannot queue it", f do
    {:ok, view, _} = live(f.conn, "/configure/instance?tab=operations")
    assert has_element?(view, "#operation-rollups_rebuild button[disabled]")
    assert has_element?(view, "#operation-card-rollups_rebuild", "Managed by deployment")

    render_submit(view, "run_operation", %{
      "operation" => %{"kind" => "rollups_rebuild", "confirmation" => "rollups_rebuild"}
    })

    assert Operations.list() == []
  end
end
