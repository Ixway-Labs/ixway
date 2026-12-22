defmodule IxwayWeb.OrgAdminControllerTest do
  use IxwayWeb.ConnCase, async: false

  alias Ixway.Operator.Settings
  alias Ixway.Org

  @admin_token "org-admin-test-token"

  setup do
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, @admin_token)
    on_exit(fn -> Application.put_env(:ixway, :admin_api_token, original) end)
    :ok
  end

  test "the API alone builds a unit, a person in it, and an identity claim", %{conn: conn} do
    assert conn |> post(~p"/api/admin/org/units", %{name: "no-auth"}) |> response(401)

    unit =
      conn
      |> authed()
      |> post(~p"/api/admin/org/units", %{name: "Engineering", kind: "department"})
      |> json_response(201)
      |> Map.fetch!("data")

    assert unit["path"] == "/engineering"

    team =
      conn
      |> authed()
      |> post(~p"/api/admin/org/units", %{name: "Platform", kind: "team", parent_id: unit["id"]})
      |> json_response(201)
      |> Map.fetch!("data")

    assert team["path"] == "/engineering/platform"

    person =
      conn
      |> authed()
      |> post(~p"/api/admin/org/principals", %{kind: "human", display_name: "Maya"})
      |> json_response(201)
      |> Map.fetch!("data")

    membership =
      conn
      |> authed()
      |> post(~p"/api/admin/org/memberships", %{
        principal_id: person["id"],
        org_unit_id: team["id"]
      })
      |> json_response(201)
      |> Map.fetch!("data")

    assert membership["valid_until"] == nil

    identity =
      conn
      |> authed()
      |> post(~p"/api/admin/org/identities", %{
        principal_id: person["id"],
        kind: "account_uuid",
        value: "acct-api"
      })
      |> json_response(201)
      |> Map.fetch!("data")

    assert identity["source"] == "manual"

    # The roster reflects all of it, and resolution agrees.
    roster = conn |> authed() |> get(~p"/api/admin/org/principals") |> json_response(200)
    row = Enum.find(roster["data"], &(&1["id"] == person["id"]))
    assert row["unit"]["path"] == "/engineering/platform"
    assert [%{"kind" => "account_uuid", "value" => "acct-api"}] = row["identities"]

    assert Org.resolve(%{account_uuid: "acct-api"}, Org.mapping()) == {:principal, person["id"]}

    tree = conn |> authed() |> get(~p"/api/admin/org/tree") |> json_response(200)
    root = Enum.find(tree["data"], &(&1["id"] == unit["id"]))
    assert [%{"members" => 1}] = root["children"]

    # Ending keeps the rows and stops them resolving.
    ended =
      conn
      |> authed()
      |> delete(~p"/api/admin/org/identities/#{identity["id"]}")
      |> json_response(200)

    assert ended["data"]["valid_until"]
    assert Org.resolve(%{account_uuid: "acct-api"}, Org.mapping()) == :unattributed

    ended =
      conn
      |> authed()
      |> delete(~p"/api/admin/org/memberships/#{membership["id"]}")
      |> json_response(200)

    assert ended["data"]["valid_until"]

    # Retire, never delete.
    retired =
      conn
      |> authed()
      |> patch(~p"/api/admin/org/principals/#{person["id"]}", %{status: "retired"})
      |> json_response(200)

    assert retired["data"]["status"] == "retired"
  end

  test "a routing default is set and read back on a principal and a unit", %{conn: conn} do
    # ADR-0086: the admin API is the surface the policy is set through; the
    # Workforce page does not yet edit it.
    unit =
      conn
      |> authed()
      |> post(~p"/api/admin/org/units", %{name: "Legal"})
      |> json_response(201)
      |> Map.fetch!("data")

    assert unit["default_intent"] == nil

    updated_unit =
      conn
      |> authed()
      |> patch(~p"/api/admin/org/units/#{unit["id"]}", %{default_intent: "ixway/frontier"})
      |> json_response(200)
      |> Map.fetch!("data")

    assert updated_unit["default_intent"] == "ixway/frontier"
    assert {:ok, %{default_intent: "ixway/frontier"}} = Org.get_unit(unit["id"])

    person =
      conn
      |> authed()
      |> post(~p"/api/admin/org/principals", %{kind: "human", display_name: "Ada"})
      |> json_response(201)
      |> Map.fetch!("data")

    assert person["default_intent"] == nil

    updated_person =
      conn
      |> authed()
      |> patch(~p"/api/admin/org/principals/#{person["id"]}", %{default_intent: "ixway/auto"})
      |> json_response(200)
      |> Map.fetch!("data")

    assert updated_person["default_intent"] == "ixway/auto"
    assert {:ok, %{default_intent: "ixway/auto"}} = Org.get_principal(person["id"])
  end

  test "the override flag is set and read back on a principal and a unit", %{conn: conn} do
    # ADR-0090 decision 1: the same admin API, one more field, and it is what
    # turns a default into a cascade the keys beneath it cannot shadow.
    unit =
      conn
      |> authed()
      |> post(~p"/api/admin/org/units", %{name: "Platform", default_intent: "ixway/auto"})
      |> json_response(201)
      |> Map.fetch!("data")

    assert unit["default_intent_override"] == false

    updated_unit =
      conn
      |> authed()
      |> patch(~p"/api/admin/org/units/#{unit["id"]}", %{default_intent_override: true})
      |> json_response(200)
      |> Map.fetch!("data")

    assert updated_unit["default_intent_override"] == true
    assert {:ok, %{default_intent_override: true}} = Org.get_unit(unit["id"])

    person =
      conn
      |> authed()
      |> post(~p"/api/admin/org/principals", %{
        kind: "human",
        display_name: "Grace",
        default_intent: "ixway/auto"
      })
      |> json_response(201)
      |> Map.fetch!("data")

    assert person["default_intent_override"] == false

    updated_person =
      conn
      |> authed()
      |> patch(~p"/api/admin/org/principals/#{person["id"]}", %{default_intent_override: true})
      |> json_response(200)
      |> Map.fetch!("data")

    assert updated_person["default_intent_override"] == true
    assert {:ok, %{default_intent_override: true}} = Org.get_principal(person["id"])
  end

  test "validation failures come back as field errors, unknown ids as 404", %{conn: conn} do
    assert %{
             "error" => %{"type" => "invalid_request", "details" => %{"fields" => %{"kind" => _}}}
           } =
             conn
             |> authed()
             |> post(~p"/api/admin/org/principals", %{kind: "robot", display_name: "x"})
             |> json_response(422)

    assert %{
             "error" => %{
               "type" => "invalid_request",
               "details" => %{"fields" => %{"display_name" => [message]}}
             }
           } =
             conn
             |> authed()
             |> post(~p"/api/admin/org/principals", %{
               kind: "human",
               display_name: String.duplicate("d", 256)
             })
             |> json_response(422)

    assert message == "should be at most 255 character(s)"

    unit_id = Ecto.UUID.generate()

    assert %{"error" => %{"type" => "not_found", "message" => not_found}} =
             conn
             |> authed()
             |> patch(~p"/api/admin/org/units/#{unit_id}", %{name: "y"})
             |> json_response(404)

    assert not_found == "No unit with id #{unit_id}."

    assert %{"error" => %{"type" => "not_found"}} =
             conn
             |> authed()
             |> delete(~p"/api/admin/org/identities/not-a-uuid")
             |> json_response(404)
  end

  test "the enterprise posture preset writes the two settings, attributed to the API", %{
    conn: conn
  } do
    assert %{"data" => %{"min_group_size" => 10, "individual_narratives" => false}} =
             conn |> authed() |> post(~p"/api/admin/org/enterprise-posture") |> json_response(200)

    assert Settings.value!("insights.min_group_size") == 10
    assert {:ok, %{source: :store}} = Settings.resolve("insights.individual_narratives")

    {:ok, _} = Settings.reset("insights.min_group_size", nil, "test")
    {:ok, _} = Settings.reset("insights.individual_narratives", nil, "test")
  end

  defp authed(conn), do: put_req_header(conn, "authorization", "Bearer " <> @admin_token)
end
