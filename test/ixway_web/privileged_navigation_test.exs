defmodule IxwayWeb.PrivilegedNavigationTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.UserToken
  alias Ixway.Repo

  test "stale settings remain readable while credential connection still requests authentication",
       %{
         conn: conn
       } do
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(conn, user)
    token = get_session(conn, :user_token)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -7201)]
    )

    response = get(conn, "/configure/providers")
    assert html_response(response, 200) =~ "settings-reauthenticate"
    assert {:ok, settings, _html} = live(conn, "/configure/providers")
    assert has_element?(settings, "#settings-reauthenticate")
    refute has_element?(settings, "#minted-token")

    response = get(conn, "/me/keys/connect")
    destination = IxwayWeb.UserAuth.login_path("/me/keys/connect")
    assert redirected_to(response) == destination

    assert Phoenix.Flash.get(response.assigns.flash, :error) ==
             "This page needs recent authentication."

    refute response.resp_body =~ "minted-token"
    refute response.resp_body =~ "gateway-topology"
    assert {:error, {:redirect, %{to: ^destination}}} = live(conn, "/me/keys/connect")
  end

  test "restricted actors are refused configuration rather than invited to elevate authentication",
       %{conn: conn} do
    conn =
      log_in_user(conn, user_fixture(%{role: "member", people_read: false, content_read: false}))

    for path <- ["/configure/providers", "/me/keys/connect"] do
      response = get(conn, path)
      assert redirected_to(response) == "/me"

      assert Phoenix.Flash.get(response.assigns.flash, :error) ==
               "This page is outside your permissions."
    end
  end
end
