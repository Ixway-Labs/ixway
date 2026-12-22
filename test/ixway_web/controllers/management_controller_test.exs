defmodule IxwayWeb.ManagementControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.ManagementFixtures
  alias Ixway.Management.Contract

  defp valid_contract!(name, value) do
    root = Contract.schema(name) |> JSV.build!()
    assert {:ok, _} = JSV.validate(value, root)
  end

  test "the identity policy endpoint uses scoped directory assertions and a revisioned receipt",
       %{conn: conn} do
    {fixture, _, _} = Ixway.OIDCFixtures.external_user_fixture()

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "expected_revision" => 0,
      "mode" => "required",
      "connection" => "company-connection"
    }

    assertion = Ixway.OIDCFixtures.directory_assertion(fixture, "directory.policy", payload)

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> assertion)
      |> post("/internal/management/v1/directory/policy", payload)

    result = json_response(response, 200)
    assert result["revision"] == 1
    assert result["connection"] == "company-connection"
    valid_contract!("identity_policy_request", payload)
    valid_contract!("identity_policy_result", result)
  end

  test "standalone management is disabled and existing admin credentials do not grant it", %{
    conn: conn
  } do
    conn =
      conn
      |> put_req_header("authorization", "Bearer ordinary-admin-token")
      |> get("/internal/management/v1/capabilities")

    assert json_response(conn, 404)["error"]["details"]["reason"] == "disabled"
  end

  test "managed discovery and operation status require their own assertion", %{conn: conn} do
    f = bound_fixture()
    unauthenticated = get(conn, "/internal/management/v1/capabilities")
    assert json_response(unauthenticated, 401)["error"]["type"] == "unauthorized"

    authenticated =
      conn
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> get("/internal/management/v1/capabilities")

    assert json_response(authenticated, 200)["installation_id"] == f.id
    assert get_resp_header(authenticated, "cache-control") == ["no-store"]
  end

  test "cleartext from outside loopback is refused even with a valid assertion", %{conn: conn} do
    f = bound_fixture()

    conn =
      %{conn | remote_ip: {192, 0, 2, 1}}
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> get("/internal/management/v1/capabilities")

    assert json_response(conn, 403)["error"]["details"]["reason"] == "tls_required"
  end

  test "endpoint captures the original scheme and replaces any prior transport assertion", %{
    conn: conn
  } do
    f = bound_fixture()

    conn =
      %{conn | remote_ip: {192, 0, 2, 1}}
      |> put_private(:ixway_management_transport, :https)
      |> put_req_header("x-forwarded-proto", "https")
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> get("/internal/management/v1/capabilities")

    assert conn.private.ixway_management_transport == :http
    assert json_response(conn, 403)["error"]["details"]["reason"] == "tls_required"
  end

  test "production SSL rewriting cannot turn HTTP into management transport authority" do
    f = bound_fixture()

    options =
      "config/prod.exs"
      |> Config.Reader.read!(env: :prod, target: :host)
      |> get_in([:ixway, IxwayWeb.Endpoint, :force_ssl])
      |> Plug.SSL.init()

    conn =
      :get
      |> Plug.Test.conn("http://localhost/internal/management/v1/capabilities")
      |> Map.put(:remote_ip, {192, 0, 2, 1})
      |> put_private(:ixway_management_transport, :http)
      |> put_req_header("x-forwarded-proto", "https")
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> Plug.SSL.call(options)

    assert conn.scheme == :https
    refute conn.halted
    conn = IxwayWeb.ManagementController.call(conn, :capabilities)
    assert json_response(conn, 403)["error"]["details"]["reason"] == "tls_required"
  end

  test "an actual TLS connection retains scoped management access", %{conn: conn} do
    f = bound_fixture()

    conn =
      %{conn | remote_ip: {192, 0, 2, 1}, scheme: :https}
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> get("https://localhost/internal/management/v1/capabilities")

    assert conn.private.ixway_management_transport == :https
    assert json_response(conn, 200)["installation_id"] == f.id
  end

  test "unauthenticated requests are budgeted per source and the scheme is case-insensitive",
       %{conn: conn} do
    f = bound_fixture()
    # An own TLS source: exhausted budgets stay cached for the whole window.
    n = System.unique_integer([:positive])
    source = %{conn | remote_ip: {10, 79, rem(div(n, 256), 256), rem(n, 256)}, scheme: :https}
    url = "https://localhost/internal/management/v1/capabilities"

    capabilities = fn authorization ->
      source |> put_req_header("authorization", authorization) |> get(url)
    end

    assert json_response(capabilities.("bearer " <> assertion(f)), 200)["installation_id"] == f.id

    # 60 failures are admitted; the one beyond them exhausts the window.
    for _ <- 1..61, do: assert(json_response(capabilities.("Bearer forged"), 401))

    refused = capabilities.("Bearer " <> assertion(f))
    assert json_response(refused, 429)["error"]["type"] == "rate_limit_error"
    assert get_resp_header(refused, "retry-after") == ["300"]

    other = %{source | remote_ip: {10, 80, 0, 1}}

    assert other
           |> put_req_header("authorization", "Bearer " <> assertion(f))
           |> get(url)
           |> json_response(200)
  end

  test "a malformed management body stays JSON even when the client accepts HTML" do
    conn =
      build_conn()
      |> put_req_header("accept", "text/html")
      |> put_req_header("content-type", "application/json")

    {400, headers, body} =
      assert_error_sent 400, fn ->
        post(conn, "/internal/management/v1/bootstrap", "{broken")
      end

    assert {"content-type", "application/json; charset=utf-8"} in headers
    assert Jason.decode!(body)["error"]["type"] == "malformed_request"
    assert IxwayWeb.MachineApi.machine?("/internal/management/v1/bootstrap")
    refute IxwayWeb.MachineApi.dialect?("/internal/management/v1/bootstrap")
  end
end
