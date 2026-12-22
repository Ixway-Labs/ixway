defmodule IxwayWeb.AllocationControllerTest do
  use IxwayWeb.ConnCase, async: false
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Allocation

  setup do
    original = Application.get_env(:ixway, :admin_api_token)
    Application.put_env(:ixway, :admin_api_token, "allocation-admin-test")
    Settings.put("routing.dispatch", %{"recovery-test" => %{"limit" => 1, "dynamic" => true}})

    Allocation.heartbeat("recovery-test", "node/incarnation", %{
      "active" => 0,
      "queued" => 0,
      "revision" => nil
    })

    on_exit(fn ->
      Application.put_env(:ixway, :admin_api_token, original)
      SettingsCache.delete("routing.dispatch")
    end)

    :ok
  end

  test "only admin can fence and release requires external proof and exact revision" do
    path = "/api/admin/routing/allocations/recovery-test"
    assert build_conn() |> post(path <> "/fence", %{owner: "node/incarnation"}) |> response(401)
    conn = build_conn() |> put_req_header("authorization", "Bearer allocation-admin-test")
    fenced = conn |> post(path <> "/fence", %{owner: "node/incarnation"}) |> json_response(200)
    revision = fenced["data"]["revision"]

    # Without the attestation the request itself is incomplete — a 422 — and
    # an owner the backend does not have names nothing — a 404. Only a fence
    # in a state the request did not assume is a 409.
    assert %{"error" => %{"type" => "external_fence_required"}} =
             conn
             |> post(path <> "/release", %{owner: "node/incarnation", revision: revision})
             |> json_response(422)

    assert %{"error" => %{"type" => "unknown_incarnation"}} =
             conn |> post(path <> "/fence", %{owner: "node/nobody"}) |> json_response(404)

    assert %{"error" => %{"type" => "already_fenced"}} =
             conn |> post(path <> "/fence", %{owner: "node/incarnation"}) |> json_response(409)

    assert %{"error" => %{"type" => "stale_fence"}} =
             conn
             |> post(path <> "/release", %{
               owner: "node/incarnation",
               revision: revision + 1,
               upstream_stopped: true,
               evidence: "Test VM terminated and upstream drained"
             })
             |> json_response(409)

    released =
      conn
      |> post(path <> "/release", %{
        owner: "node/incarnation",
        revision: revision,
        upstream_stopped: true,
        evidence: "Test VM terminated and upstream drained"
      })
      |> json_response(200)

    assert released["data"]["held"] == 0
    assert released["data"]["fenced"]

    assert conn
           |> get(path)
           |> json_response(200)
           |> get_in(["data", "owners", "node/incarnation", "released_by"]) == "service:admin_api"
  end
end
