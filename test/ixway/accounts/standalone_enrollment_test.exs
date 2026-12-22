defmodule Ixway.Accounts.StandaloneEnrollmentTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ixway.OIDCFixtures
  alias Ixway.{Access, Accounts, Installation, Release, Repo}
  alias Ixway.Accounts.{ExternalIdentity, OIDC, Passkey, Scope, StandaloneEnrollment, User}

  setup do
    oidc_config_fixture()
    Application.put_env(:ixway, OIDC, Keyword.put(OIDC.config(), :standalone_enrollment, true))
    {:ok, %{mode: "standalone"}} = Installation.ensure(mode: :standalone)

    scope =
      user_fixture(%{role: "owner"})
      |> set_password()
      |> authenticated_fixture()
      |> Scope.for_user()

    %{scope: scope, binding: binding_payload()}
  end

  test "an existing owner confirms both identities, preserves authority and signs in through its provider",
       %{scope: scope, binding: binding} do
    device = passkey_fixture(scope.user, "Old local device")
    sibling = passkey_fixture(user_fixture(), "Another user’s device")
    {:ok, attempt} = begin_attempt(scope)
    assert {:error, :invalid_identity} = OIDC.finish_login(attempt, verified(binding))

    assert {:ok, %{"subject" => subject}} =
             StandaloneEnrollment.stage(attempt, verified(binding), scope)

    assert subject == binding["subject"]
    assert Access.current(scope)
    refute Repo.exists?(ExternalIdentity)
    assert Repo.get!(Passkey, device.id)
    assert {:ok, id} = StandaloneEnrollment.confirm(attempt, scope)
    assert id == scope.user.id
    updated = Repo.get!(User, id)
    assert updated.role == scope.role
    assert updated.identity_source == "external"
    refute updated.hashed_password
    refute Repo.get(Passkey, device.id)
    assert Repo.get!(Passkey, sibling.id)

    assert {:ok, %{binding_status: "active", access_version: version}} =
             Release.standalone_signin_status(id)

    assert version == updated.access_version
    refute Access.current(scope)
    assert {:error, _} = StandaloneEnrollment.confirm(attempt, scope)

    {token, account} = external_session_fixture(binding)
    assert account.id == id
    assert Access.assured?(Scope.for_user(account))
    assert {:error, :last_owner} = Release.revoke_standalone_signin(id, updated.access_version)
    user_fixture(%{role: "owner"})

    assert {:error, :stale_version} =
             Release.revoke_standalone_signin(id, updated.access_version + 1)

    assert {:ok, next} = Release.revoke_standalone_signin(id, updated.access_version)
    assert next.status == "suspended"
    assert {:ok, %{binding_status: "revoked"}} = Release.standalone_signin_status(id)
    refute Accounts.get_user_by_session_token(token)

    assert {:error, :forbidden} =
             Access.update_user(
               Access.deployment_operator(),
               id,
               %{status: "active"},
               next.access_version
             )
  end

  test "requiring a connection proves both owners, fences old sessions, and allows operator recovery",
       %{scope: owner, binding: binding} do
    require_company = fn revision ->
      on_fixture_clock(fn ->
        Release.configure_standalone_signin(:required, "company", revision)
      end)
    end

    assert {:error, :verified_owner_login_required} = require_company.(0)
    {:ok, attempt} = begin_attempt(owner)
    assert {:ok, _} = StandaloneEnrollment.stage(attempt, verified(binding), owner)
    assert {:ok, _} = StandaloneEnrollment.confirm(attempt, owner)
    {other, _} = external_session_fixture(binding, %{"identity_provider" => "unrelated"})
    assert {:error, :verified_owner_login_required} = require_company.(0)
    {company, _} = external_session_fixture(binding, %{"identity_provider" => "company"})
    assert {:error, :verified_recovery_owner_required} = require_company.(0)
    recovery = user_fixture(%{role: "owner"}) |> set_password()
    cipher = Accounts.MFA.encrypt(:crypto.strong_rand_bytes(20), recovery.id)

    recovery
    |> Ecto.Changeset.change(totp_secret: cipher)
    |> Repo.update!()
    |> authenticated_fixture()

    assert {:error, :revision_conflict} = require_company.(9)
    assert {:ok, %{"mode" => "required", "revision" => 1}} = require_company.(0)
    refute Accounts.get_user_by_session_token(other)
    refute Accounts.get_user_by_session_token(company)
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")
    assert {:error, _} = OIDC.finish_login(attempt, auth_fixture(binding))
    assert {_, _} = external_session_fixture(binding, %{"identity_provider" => "company"})

    assert {:ok, %{"mode" => "optional", "revision" => 2}} =
             Release.configure_standalone_signin(:optional, nil, 1)

    assert {_, _} = external_session_fixture(binding)
  end

  test "candidate belongs to the exact local session and requires fresh returned MFA",
       %{scope: scope, binding: binding} do
    other = scope.user |> authenticated_fixture() |> Scope.for_user()
    {:ok, attempt} = begin_attempt(scope)
    assert {:error, _} = StandaloneEnrollment.stage(attempt, verified(binding), other)

    assert {:error, _} =
             StandaloneEnrollment.stage(attempt, verified(binding, %{"acr" => "password"}), scope)

    assert {:error, _} =
             StandaloneEnrollment.stage(
               attempt,
               verified(binding, %{"auth_time" => System.system_time(:second) - 120}),
               scope
             )

    assert {:ok, _} = StandaloneEnrollment.stage(attempt, verified(binding), scope)
    assert {:error, _} = StandaloneEnrollment.confirm(attempt, other)
    Repo.delete!(Repo.get!(Accounts.UserToken, scope.auth_session_id))
    assert {:error, _} = StandaloneEnrollment.confirm(attempt, scope)
    refute Repo.exists?(ExternalIdentity)
  end

  test "an already bound subject cannot link a second account and email does not select it",
       %{scope: first, binding: binding} do
    second = user_fixture() |> set_password() |> authenticated_fixture() |> Scope.for_user()
    auth = verified(binding, %{"email" => second.user.email, "email_verified" => true})

    for {scope, expected} <- [
          {first, {:ok, first.user.id}},
          {second, {:error, :identity_unavailable}}
        ] do
      {:ok, attempt} = begin_attempt(scope)
      assert {:ok, _} = StandaloneEnrollment.stage(attempt, auth, scope)
      assert StandaloneEnrollment.confirm(attempt, scope) == expected
    end

    assert Access.current(second)
    assert Repo.one!(ExternalIdentity).user_id == first.user.id
  end

  test "only the initiating session can discard its reviewed identity", %{
    scope: scope,
    binding: binding
  } do
    {:ok, attempt} = begin_attempt(scope)
    assert {:ok, _} = StandaloneEnrollment.stage(attempt, verified(binding), scope)
    other = scope.user |> authenticated_fixture() |> Scope.for_user()
    assert :ok = StandaloneEnrollment.discard(attempt, other)
    assert :ok = StandaloneEnrollment.discard(attempt, scope)
    assert {:error, :invalid_attempt} = StandaloneEnrollment.confirm(attempt, scope)
    refute Repo.exists?(ExternalIdentity)
  end

  test "operator may close enrollment before confirmation", %{scope: scope, binding: binding} do
    {:ok, attempt} = begin_attempt(scope)
    assert {:ok, _} = StandaloneEnrollment.stage(attempt, verified(binding), scope)
    Application.put_env(:ixway, OIDC, Keyword.delete(OIDC.config(), :standalone_enrollment))
    assert {:error, _} = StandaloneEnrollment.confirm(attempt, scope)
    assert {:error, _} = StandaloneEnrollment.begin_login(scope, nil)
    refute Repo.exists?(ExternalIdentity)
  end

  test "managed deployments keep enrollment closed even with the feature switch on", %{
    scope: scope
  } do
    Ixway.ManagementFixtures.managed_fixture()
    refute StandaloneEnrollment.enabled?()

    assert {:error, :standalone_required} =
             Release.require_company_signin("company", scope.user.id, 0)

    assert {:error, :current_company_policy_required} =
             Release.admit_company_member(%{
               account_id: Ecto.UUID.generate(),
               issuer: OIDC.config()[:issuer],
               client_id: OIDC.config()[:client_id],
               subject: "company-user",
               email: "staff@example.invalid",
               policy_revision: 0
             })

    assert {:error, _} = StandaloneEnrollment.begin_login(scope, nil)
    assert {:error, _} = Release.revoke_standalone_signin(scope.user.id, scope.access_version)
  end

  defp begin_attempt(scope) do
    with {:ok, attempt} <- StandaloneEnrollment.begin_login(scope, nil),
         :ok <- OIDC.consume_login(attempt, "oidc_step_up"),
         do: {:ok, attempt}
  end

  defp verified(binding, overrides \\ %{}),
    do: %{auth_fixture(binding, overrides) | provider: :oidc_step_up}
end
