defmodule IxwayWeb.MagicLinkAdmissionTest do
  use IxwayWeb.ConnCase, async: false

  import Ecto.Query
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{AccessGrant, Admission, Invitation, Scope, User, UserToken}

  test "a valid pending cohort link cannot admit through remember me or the confirmed action", %{
    conn: conn
  } do
    for confirmed <- [nil, DateTime.utc_now(:second)] do
      pending = unconfirmed_user_fixture(%{status: "pending", role: "member"})
      pending = Repo.update!(Ecto.Changeset.change(pending, confirmed_at: confirmed))
      token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))
      assert {:error, :admission_required} = Accounts.magic_link_login_preview(token)

      for remember <- [nil, "true"] do
        params = %{"token" => token}
        params = if remember, do: Map.put(params, "remember_me", remember), else: params

        denied =
          post(conn, ~p"/users/log-in", %{
            "user" => params,
            "_action" => "confirmed"
          })

        assert_admission_denied(denied)
        assert Repo.get!(User, pending.id).status == "pending"
        assert Repo.get!(User, pending.id).confirmed_at == confirmed
        refute Repo.get_by(AccessGrant, user_id: pending.id)

        refute Repo.exists?(
                 from t in UserToken, where: t.user_id == ^pending.id and t.context == "session"
               )

        assert Accounts.get_user_by_magic_link_token(token).id == pending.id
      end
    end
  end

  for withdrawal <- [:revoked, :inviter_suspended] do
    @withdrawal withdrawal
    test "the login submit rechecks #{@withdrawal} admission after a successful preview", %{
      conn: conn
    } do
      owner = user_fixture(%{role: "owner"})

      {:ok, {invitation, invite}} =
        Access.invite(Scope.for_user(owner), %{email: unique_user_email()})

      {:ok, pending} =
        Accounts.register_user(%{email: invitation.email, invitation_token: invite})

      token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))
      assert {:ok, _} = Accounts.magic_link_login_preview(token)

      case @withdrawal do
        :revoked ->
          assert {:ok, _} = Admission.revoke_invitation(Scope.for_user(owner), invitation.id)

        :inviter_suspended ->
          Repo.update!(Ecto.Changeset.change(owner, status: "suspended"))
      end

      denied =
        post(conn, ~p"/users/log-in", %{
          user: %{token: token, remember_me: "true", invitation_decision: "accept"}
        })

      assert_admission_denied(denied)
      assert Repo.get!(User, pending.id).status == "pending"
      refute Repo.get!(Invitation, invitation.id).accepted_at
      refute Repo.get_by(AccessGrant, user_id: pending.id)
      assert Accounts.get_user_by_magic_link_token(token).id == pending.id
    end
  end

  test "unverified preseeded passwords receive safe recovery feedback instead of confirmation", %{
    conn: conn
  } do
    for status <- ~w(active pending) do
      user = unconfirmed_user_fixture(%{status: status, role: "member"})
      user = Repo.update!(Ecto.Changeset.change(user, hashed_password: "preexisting hash"))
      token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))

      denied =
        post(conn, ~p"/users/log-in", %{
          "_action" => "confirmed",
          "user" => %{"token" => token, "remember_me" => "true"}
        })

      assert redirected_to(denied) == ~p"/users/log-in"
      assert Phoenix.Flash.get(denied.assigns.flash, :error) =~ "credential recovery"
      refute Phoenix.Flash.get(denied.assigns.flash, :info)
      refute get_session(denied, :user_token)
      refute denied.resp_cookies["_ixway_web_user_remember_me"]
      current = Repo.get!(User, user.id)
      assert current.status == status
      assert current.hashed_password == "preexisting hash"
      refute current.confirmed_at
      assert Accounts.get_user_by_magic_link_token(token).id == user.id
    end
  end

  test "invalid expired and suspended links retain neutral failure feedback", %{conn: conn} do
    pending = unconfirmed_user_fixture(%{status: "pending", role: "member"})
    {expired, hash} = generate_user_magic_link_token(pending)
    offset_user_token(hash, -901, :second)
    user = user_fixture()
    {suspended, _} = generate_user_magic_link_token(user)
    Repo.update!(Ecto.Changeset.change(user, status: "suspended"))

    for token <- ["invalid", expired, suspended] do
      denied = post(conn, ~p"/users/log-in", %{user: %{token: token, remember_me: "true"}})
      assert redirected_to(denied) == ~p"/users/log-in"

      assert Phoenix.Flash.get(denied.assigns.flash, :error) ==
               "The link is invalid or it has expired."

      refute get_session(denied, :user_token)
      refute denied.resp_cookies["_ixway_web_user_remember_me"]
    end
  end

  defp assert_admission_denied(conn) do
    assert redirected_to(conn) == ~p"/users/log-in"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "account still needs admission"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "current invitation"
    refute Phoenix.Flash.get(conn.assigns.flash, :info)
    refute get_session(conn, :user_token)
    refute conn.resp_cookies["_ixway_web_user_remember_me"]
  end
end
