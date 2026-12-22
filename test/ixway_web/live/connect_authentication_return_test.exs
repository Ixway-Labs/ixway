defmodule IxwayWeb.ConnectAuthenticationReturnTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  import Phoenix.LiveViewTest

  alias Ixway.Accounts.{MFA, Scope, UserToken}
  alias Ixway.Gateway.Key
  alias Ixway.Repo
  alias IxwayWeb.{AccessPolicy, UserAuth}

  test "direct stale Connect entry returns through password and factor without issuing credentials",
       %{
         conn: conn
       } do
    user = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    conn = log_in_user(conn, authenticated_fixture(user))
    expire(user)
    before_keys = Repo.aggregate(Key, :count)
    destination = UserAuth.login_path("/me/keys/connect")

    assert {:error, {:redirect, %{to: ^destination}}} = live(conn, "/me/keys/connect")
    {:ok, login, _} = live(conn, destination)

    login_form =
      form(login, "#login_form_password",
        user: %{
          email: user.email,
          password: valid_user_password(),
          return_to: "/me/keys/connect"
        }
      )

    render_submit(login_form)
    challenge = follow_trigger_action(login_form, conn)
    assert redirected_to(challenge) == ~p"/users/log-in/authenticator"
    {:ok, verify, _} = live(challenge, ~p"/users/log-in/authenticator")

    signed_in =
      verify
      |> form("#login-mfa-form", user: %{totp_code: MFA.code(secret)})
      |> submit_form(challenge)

    assert redirected_to(signed_in) == "/me/keys/connect"
    {:ok, returned, _} = live(signed_in, "/me/keys/connect")
    assert has_element?(returned, "#connect-harness-form")
    assert Repo.aggregate(Key, :count) == before_keys
  end

  test "an unenrolled owner keeps Connect as the password sign-in destination", %{conn: conn} do
    user = user_fixture(%{role: "owner"}) |> set_password()
    conn = log_in_user(conn, user)
    expire(user)
    destination = UserAuth.login_path("/me/keys/connect")

    assert {:error, {:redirect, %{to: ^destination}}} = live(conn, "/me/keys/connect")
    {:ok, login, _} = live(conn, destination)

    assert has_element?(
             login,
             ~s(#login_form_password input[name="user[return_to]"][value="/me/keys/connect"])
           )

    assert has_element?(login, "#reauth-explanation", "Authenticator setup is optional")
    refute has_element?(login, "#connect-harness-form")
  end

  test "withdrawn authority is refused instead of offered authentication recovery", %{conn: conn} do
    user = user_fixture(%{role: "owner"})
    conn = log_in_user(conn, user)
    expire(user)

    Repo.update!(
      Ecto.Changeset.change(user, role: "member", access_version: user.access_version + 1)
    )

    assert {:error, {:redirect, %{to: "/me"}}} = live(conn, "/me/keys/connect")
  end

  test "authentication destinations reject external, malformed and nested hints" do
    user = user_fixture(%{role: "owner"})
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    caller = Scope.for_user(user)

    for hint <- [
          "https://attacker.example/connect",
          "//attacker.example/connect",
          "%2Fconnect",
          "/connect?return_to=https://attacker.example",
          %{"path" => "/me/keys/connect"},
          ["/me/keys/connect"]
        ] do
      assert AccessPolicy.authentication_path(caller, hint) == "/users/log-in"
    end
  end

  defp expire(user) do
    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [authenticated_method: "magic_link", mfa_verified_at: nil]
    )
  end
end
