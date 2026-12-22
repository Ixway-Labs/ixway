defmodule IxwayWeb.AuthorityManifestControllerTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.AuthorityFixtures, only: [signed: 3]
  alias Ixway.{AuthorityFixtures, AuthorityManifestFixtures, ManagedAuthority}

  test "manifest pages and lease publication use scoped HTTPS management and no-store responses",
       %{conn: conn} do
    {f, owner, binding} = Ixway.OIDCFixtures.external_user_fixture()
    {hash, [page]} = AuthorityManifestFixtures.pages(f, [AuthorityFixtures.principal(binding)])
    path = "/internal/management/v1/authority/manifests/pages"
    assert json_response(post(conn, path, page), 401)["error"]["type"] == "unauthorized"
    token = signed(f, page, "authority.manifest.stage")

    insecure =
      %{conn | remote_ip: {192, 0, 2, 1}} |> put_req_header("authorization", "Bearer " <> token)

    assert json_response(post(insecure, path, page), 403)["error"]["details"]["reason"] ==
             "tls_required"

    response = conn |> put_req_header("authorization", "Bearer " <> token) |> post(path, page)
    assert json_response(response, 200)["complete"]
    assert get_resp_header(response, "cache-control") == ["no-store"]
    publication = AuthorityManifestFixtures.lease(f, hash)

    response =
      conn
      |> put_req_header(
        "authorization",
        "Bearer " <> signed(f, publication, "authority.manifest.publish")
      )
      |> post("/internal/management/v1/authority/manifests/publish", publication)

    assert json_response(response, 200)["revision"] == 2
    assert get_resp_header(response, "cache-control") == ["no-store"]
    assert ManagedAuthority.user?(owner.id)
  end
end
