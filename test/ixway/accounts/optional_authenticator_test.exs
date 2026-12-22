defmodule Ixway.Accounts.OptionalAuthenticatorTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{Assurance, MFA, Scope, User, UserToken}

  test "recent persisted password sessions have assurance without enrolling or inventing MFA" do
    for role <- ~w(owner operator project_admin analyst member) do
      scope = password_scope(role)
      session = Repo.get!(UserToken, scope.auth_session_id)
      user = Repo.get!(User, scope.user.id)

      for build <- [:prod, :test, :dev] do
        assert Assurance.assured?(scope, build)
      end

      assert Access.assured?(scope)
      refute scope.mfa_verified_at
      refute scope.user.totp_secret
      assert Repo.get!(UserToken, scope.auth_session_id) == session
      assert Repo.get!(User, scope.user.id) == user
      assert Access.allowed?(scope, :operator_manage) == role in ~w(owner operator)
    end
  end

  test "password-only assurance rejects expired future missing and borrowed session authority" do
    scope = password_scope("owner")

    for age <- [7200, -60] do
      at = DateTime.add(DateTime.utc_now(:second), -age)

      Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
        set: [authenticated_at: at]
      )

      refute Access.allowed?(scope, :operator_manage)

      refute Access.allowed?(
               %{scope | authenticated_at: DateTime.utc_now(:second)},
               :operator_manage
             )
    end

    other = password_scope("owner")
    refute Access.allowed?(%{scope | auth_session_id: other.auth_session_id}, :operator_manage)
    refute Access.allowed?(%{other | auth_session_id: nil}, :operator_manage)
    Repo.delete!(Repo.get!(UserToken, other.auth_session_id))
    refute Access.allowed?(other, :operator_manage)
  end

  test "password-only assurance remains usable after twenty minutes" do
    scope = password_scope("owner")
    old = DateTime.add(DateTime.utc_now(:second), -1200, :second)

    Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
      set: [authenticated_at: old]
    )

    assert Access.allowed?(scope, :operator_manage)
  end

  test "enrollment immediately requires MFA and forged enrollment or method fields cannot bypass it" do
    scope = password_scope("owner")
    secret = :crypto.strong_rand_bytes(20)

    Repo.update!(
      Ecto.Changeset.change(scope.user, totp_secret: MFA.encrypt(secret, scope.user.id))
    )

    refute Access.allowed?(scope, :operator_manage)
    refute Access.allowed?(%{scope | user: %{scope.user | totp_secret: nil}}, :operator_manage)

    {:ok, proof} = MFA.authenticate(Access.current(scope).user, MFA.code(secret))
    token = Accounts.generate_user_session_token(proof)
    {verified, _} = Accounts.get_user_by_session_token(token)
    assert Access.allowed?(Scope.for_user(verified), :operator_manage)
  end

  test "email sessions and inactive accounts do not gain password-only privileges" do
    scope = password_scope("owner")

    Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
      set: [authenticated_method: "magic_link"]
    )

    refute Access.allowed?(scope, :operator_manage)
    refute Access.allowed?(%{scope | authenticated_method: "password"}, :operator_manage)

    for status <- ~w(pending suspended closed) do
      scope = password_scope("owner")
      Repo.update!(Ecto.Changeset.change(scope.user, status: status))
      refute Access.allowed?(scope, :operator_manage)
    end
  end

  defp password_scope(role) do
    user = user_fixture(%{role: role}) |> set_password()
    verified = Accounts.get_user_by_email_and_password(user.email, valid_user_password())

    token =
      Accounts.generate_user_session_token(%{
        verified
        | authenticated_at: DateTime.utc_now(:second),
          authenticated_method: "password"
      })

    {current, _} = Accounts.get_user_by_session_token(token)
    Scope.for_user(current)
  end
end
