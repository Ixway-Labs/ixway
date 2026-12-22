defmodule IxwayWeb.DevelopmentAssuranceSecurityTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{Assurance, Invitation, MFA, Scope, UserToken}

  test "runtime flags and client claims cannot turn email into password assurance", %{
    conn: conn
  } do
    spoof_development_environment()

    for method <- ~w(password magic_link) do
      owner = user_fixture(%{role: "owner"}) |> set_password()

      credentials =
        if method == "password" do
          %{"email" => owner.email, "password" => valid_user_password()}
        else
          token = extract_user_token(&Accounts.deliver_login_instructions(owner, &1))
          %{"token" => token}
        end

      credentials = Map.merge(credentials, spoofed_claims())

      login =
        conn
        |> init_test_session(%{
          build_environment: :dev,
          environment: "dev",
          development_owner: true,
          mfa_verified_at: DateTime.utc_now(:second),
          authenticated_method: "password"
        })
        |> post(~p"/users/log-in", %{"user" => credentials, "environment" => "dev"})

      assert token = get_session(login, :user_token)
      {authenticated, _} = Accounts.get_user_by_session_token(token)
      current = Scope.for_user(authenticated)
      assert current.authenticated_method == method
      refute current.mfa_verified_at
      refute current.user.totp_secret
      assert Assurance.assured?(current, :dev)
      refute Access.development_owner?(current)
      assert Access.assured?(current) == (method == "password")
      assert Access.allowed?(current, :access_manage) == (method == "password")

      email = unique_user_email()

      if method == "password" do
        assert {:ok, _} = Access.invite(current, %{email: email})
        assert Repo.get_by(Invitation, email: email)
      else
        assert {:error, :forbidden} = Access.invite(current, %{email: email})
        refute Repo.get_by(Invitation, email: email)
      end
    end
  end

  test "an enrolled owner must still authenticate the factor despite development and assurance claims",
       %{conn: conn} do
    spoof_development_environment()
    owner = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))
    sessions_before = session_count(owner.id)
    magic = extract_user_token(&Accounts.deliver_login_instructions(owner, &1))

    for credentials <- [
          %{"email" => owner.email, "password" => valid_user_password()},
          %{"token" => magic}
        ] do
      rejected =
        post(conn, ~p"/users/log-in", %{
          "user" => Map.merge(credentials, spoofed_claims())
        })

      assert redirected_to(rejected) == ~p"/users/log-in/authenticator"
      assert get_session(rejected, :login_mfa)
      refute get_session(rejected, :user_token)
      refute rejected.resp_cookies["_ixway_web_user_remember_me"]
      assert session_count(owner.id) == sessions_before
    end

    successful =
      post(conn, ~p"/users/log-in", %{
        "user" => %{
          "email" => owner.email,
          "password" => valid_user_password(),
          "totp_code" => MFA.code(secret)
        }
      })

    assert token = get_session(successful, :user_token)
    {authenticated, _} = Accounts.get_user_by_session_token(token)
    current = Scope.for_user(authenticated)
    assert Access.assured?(current)
    assert Access.allowed?(current, :access_manage)
    refute Assurance.development_owner?(current, :dev)
    assert Assurance.assured?(current, :dev)
  end

  defp spoofed_claims do
    %{
      "build_environment" => "dev",
      "environment" => "dev",
      "development_owner" => "true",
      "mfa_required" => "false",
      "role" => "owner",
      "authenticated_method" => "password",
      "authenticated_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
      "mfa_verified_at" => DateTime.to_iso8601(DateTime.utc_now(:second)),
      "remember_me" => "true"
    }
  end

  defp spoof_development_environment do
    for {key, value} <- [
          build_environment: :dev,
          environment: :dev,
          development_owner: true,
          require_mfa: false
        ] do
      previous = Application.fetch_env(:ixway, key)
      Application.put_env(:ixway, key, value)
      on_exit(fn -> restore_application_env(key, previous) end)
    end

    for {key, value} <- [
          {"MIX_ENV", "dev"},
          {"IXWAY_ENV", "dev"},
          {"IXWAY_REQUIRE_MFA", "false"},
          {"IXWAY_DEVELOPMENT_OWNER", "true"}
        ] do
      previous = System.get_env(key)
      System.put_env(key, value)
      on_exit(fn -> restore_system_env(key, previous) end)
    end
  end

  defp restore_application_env(key, {:ok, value}),
    do: Application.put_env(:ixway, key, value)

  defp restore_application_env(key, :error), do: Application.delete_env(:ixway, key)
  defp restore_system_env(key, nil), do: System.delete_env(key)
  defp restore_system_env(key, value), do: System.put_env(key, value)

  defp session_count(user_id),
    do:
      Repo.aggregate(
        from(t in UserToken, where: t.user_id == ^user_id and t.context == "session"),
        :count
      )
end
