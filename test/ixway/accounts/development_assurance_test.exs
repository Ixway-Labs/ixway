defmodule Ixway.Accounts.DevelopmentAssuranceTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.{Assurance, MFA, Scope, User, UserToken}

  test "development owners can use a current password or magic session without manufacturing MFA" do
    for method <- ~w(password magic_link) do
      scope = primary_scope("owner", method)
      user_before = Repo.get!(User, scope.user.id)
      session_before = Repo.get!(UserToken, scope.auth_session_id)

      assert Assurance.development_owner?(scope, :dev)
      assert Assurance.assured?(scope, :dev)
      assert scope.user.role == "owner" and scope.user.status == "active"
      refute scope.user.totp_secret
      refute scope.mfa_verified_at
      assert Repo.get!(User, scope.user.id) == user_before
      assert Repo.get!(UserToken, scope.auth_session_id) == session_before
    end
  end

  test "unenrolled password assurance works in every build without extending email assurance" do
    for method <- ~w(password magic_link) do
      scope = primary_scope("owner", method)

      for environment <- [:test, :prod, :staging, :unknown, nil, "dev"] do
        refute Assurance.development_owner?(scope, environment)
        assert Assurance.assured?(scope, environment) == (method == "password")
      end
    end

    scope = user_fixture(%{role: "owner"}) |> Scope.for_user()

    for environment <- [:dev, :test, :prod, :staging, nil] do
      assert Assurance.assured?(scope, environment)
    end
  end

  test "the development email exception is limited to confirmed active human organization owners" do
    for role <- ~w(operator project_admin analyst member) do
      scope = primary_scope(role, "password")
      refute Assurance.development_owner?(scope, :dev)
      assert Assurance.assured?(scope, :dev)
      refute Assurance.assured?(primary_scope(role, "magic_link"), :dev)
    end

    owner = primary_scope("owner", "magic_link")

    for status <- ~w(pending suspended closed) do
      supplied = %{owner | user: %{owner.user | status: status}}
      refute Assurance.development_owner?(supplied, :dev)
      refute Assurance.assured?(supplied, :dev)
    end

    unconfirmed = %{owner | user: %{owner.user | confirmed_at: nil}}
    refute Assurance.development_owner?(unconfirmed, :dev)
    refute Assurance.assured?(unconfirmed, :dev)

    for actor_type <- [:system, :service] do
      supplied = %{owner | actor_type: actor_type}
      refute Assurance.development_owner?(supplied, :dev)
      refute Assurance.assured?(supplied, :dev)
    end

    refute Assurance.development_owner?(nil, :dev)
    refute Assurance.assured?(nil, :dev)
  end

  test "development assurance needs matching current session identities and a recognized primary method" do
    owner = primary_scope("owner", "magic_link")

    for supplied <- [
          %{owner | auth_session_id: nil},
          %{owner | user: %{owner.user | auth_session_id: nil}},
          %{owner | auth_session_id: Ecto.UUID.generate()},
          %{owner | user: %{owner.user | auth_session_id: Ecto.UUID.generate()}},
          %{owner | authenticated_method: nil},
          %{owner | authenticated_method: "legacy"},
          %{owner | authenticated_method: "development"}
        ] do
      refute Assurance.assured?(supplied, :dev)
    end
  end

  test "development primary authentication must remain within two hours and cannot be future dated" do
    owner = primary_scope("owner", "magic_link")

    for {age, expected} <- [{0, true}, {601, true}, {7198, true}, {7200, false}, {-60, false}] do
      authenticated_at = DateTime.add(DateTime.utc_now(:second), -age, :second)
      scope = %{owner | authenticated_at: authenticated_at}
      assert Assurance.assured?(scope, :dev) == expected
    end

    refute Assurance.assured?(%{owner | authenticated_at: nil}, :dev)
  end

  test "enrolling a factor immediately restores password and current MFA requirements in development" do
    owner = primary_scope("owner", "password")
    assert Assurance.assured?(owner, :dev)
    secret = :crypto.strong_rand_bytes(20)

    Repo.update!(
      Ecto.Changeset.change(owner.user, totp_secret: MFA.encrypt(secret, owner.user.id))
    )

    current = Access.current(owner)
    refute Assurance.development_owner?(current, :dev)
    refute Assurance.assured?(current, :dev)
    put_session_assurance(current, "password", DateTime.utc_now(:second))
    current = Access.current(owner)
    assert Assurance.assured?(current, :dev)
    assert Assurance.assured?(current, :prod)

    put_session_assurance(current, "magic_link", DateTime.utc_now(:second))
    refute Assurance.assured?(Access.current(owner), :dev)

    old = DateTime.add(DateTime.utc_now(:second), -7201, :second)
    put_session_assurance(current, "password", old)
    refute Assurance.assured?(Access.current(owner), :dev)
  end

  test "the test build accepts an unenrolled owner's password but not development email assurance" do
    for method <- ~w(password magic_link) do
      owner = primary_scope("owner", method)
      assert Assurance.assured?(owner, :dev)
      refute Access.development_owner?(owner)
      assert Access.assured?(owner) == (method == "password")

      for action <- [:access_manage, :secret_manage, :maintenance_run, :operator_manage] do
        assert Access.allowed?(owner, action) == (method == "password")
      end
    end
  end

  test "current persisted identity rejects forged owner and assurance fields" do
    member = primary_scope("member", "magic_link")
    now = DateTime.utc_now(:second)

    forged = %{
      member
      | user: %{
          member.user
          | role: "owner",
            authenticated_method: "password",
            authenticated_at: now,
            mfa_verified_at: now
        },
        role: "owner",
        authenticated_method: "password",
        authenticated_at: now,
        mfa_verified_at: now,
        permissions: MapSet.new(Access.actions())
    }

    current = Access.current(forged)
    assert current.user.role == "member"
    assert current.authenticated_method == "magic_link"
    refute current.mfa_verified_at
    refute Assurance.assured?(current, :dev)
    refute Access.allowed?(forged, :access_manage)
  end

  test "revoked expired borrowed and inactive sessions cannot enter development eligibility through current authority" do
    for status <- ~w(pending suspended closed) do
      owner = primary_scope("owner", "password")
      Repo.update!(Ecto.Changeset.change(owner.user, status: status))
      refute Access.current(owner)
      refute Assurance.assured?(Access.current(owner), :dev)
      refute Access.allowed?(owner, :access_manage)
    end

    owner = primary_scope("owner", "magic_link")
    other = primary_scope("owner", "magic_link")
    borrowed = %{owner | auth_session_id: other.auth_session_id}
    refute Access.current(borrowed)
    refute Assurance.assured?(Access.current(borrowed), :dev)

    Repo.update_all(from(t in UserToken, where: t.id == ^owner.auth_session_id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    refute Access.current(owner)
    refute Assurance.assured?(Access.current(owner), :dev)

    Repo.delete!(Repo.get!(UserToken, other.auth_session_id))
    refute Access.current(other)
    refute Assurance.assured?(Access.current(other), :dev)
  end

  test "current development policy rejects stale persisted primary authentication despite supplied freshness" do
    owner = primary_scope("owner", "magic_link")
    old = DateTime.add(DateTime.utc_now(:second), -7201, :second)

    Repo.update_all(from(t in UserToken, where: t.id == ^owner.auth_session_id),
      set: [authenticated_at: old]
    )

    forged = %{owner | authenticated_at: DateTime.utc_now(:second)}
    assert %Scope{authenticated_at: ^old} = current = Access.current(forged)
    refute Assurance.assured?(current, :dev)
    refute Access.allowed?(forged, :access_manage)
  end

  defp primary_scope(role, method) do
    user = user_fixture(%{role: role}) |> set_password()
    scope = Scope.for_user(user)
    put_session_assurance(scope, method, nil)
    Access.current(scope)
  end

  defp put_session_assurance(scope, method, factor_at) do
    Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
      set: [authenticated_method: method, mfa_verified_at: factor_at]
    )
  end
end
