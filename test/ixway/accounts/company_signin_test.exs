defmodule Ixway.Accounts.CompanySigninTest do
  use Ixway.DataCase, async: false
  import Ecto.Query
  import Ixway.AccountsFixtures
  import Ixway.OIDCFixtures
  alias Ixway.{Access, Accounts, Installation, Release, Repo}
  alias Ixway.Accounts.{MFA, OIDC, Scope, StandaloneEnrollment, UserToken}
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest, only: [live: 2]
  @endpoint IxwayWeb.Endpoint

  setup do
    oidc_config_fixture()
    Application.put_env(:ixway, OIDC, Keyword.put(OIDC.config(), :standalone_enrollment, true))
    {:ok, _} = Installation.ensure(mode: :standalone)

    native = user_fixture(%{role: "owner"}) |> set_password()
    scope = Scope.for_user(native)
    broker = binding_payload()
    {:ok, attempt} = StandaloneEnrollment.begin_login(scope, nil)
    :ok = OIDC.consume_login(attempt, "oidc_step_up")

    {:ok, _} =
      StandaloneEnrollment.stage(
        attempt,
        %{auth_fixture(broker) | provider: :oidc_step_up},
        scope
      )

    {:ok, _} = StandaloneEnrollment.confirm(attempt, scope)
    {external, _} = external_session_fixture(broker, %{"identity_provider" => "company"})

    owner = user_fixture(%{role: "owner"}) |> set_password()
    secret = :crypto.strong_rand_bytes(20)

    owner =
      owner |> Ecto.Changeset.change(totp_secret: MFA.encrypt(secret, owner.id)) |> Repo.update!()

    Repo.delete_all(from t in UserToken, where: t.user_id == ^owner.id)

    %{owner: owner, secret: secret, external: external, broker: broker, enrolled: native}
  end

  test "activation names a verified recovery owner and waits for admitted local colleagues to finish",
       state do
    other = user_fixture(%{role: "owner"}) |> set_password()
    assert {:error, :verified_recovery_owner_required} = activate(other.id)
    assert {:error, :verified_recovery_owner_required} = activate(state.owner.id)
    _session = local_login(state.owner, state.secret)
    assert {:error, :local_accounts_pending} = activate(state.owner.id)
    assert {:error, :verified_recovery_owner_required} = activate(other.id)
    suspend(other)

    assert {:error, :revision_conflict} =
             Release.require_company_signin("company", state.owner.id, 2)

    assert {:ok, %{"scope" => "installation", "recovery_owner_id" => id}} =
             activate(state.owner.id)

    assert id == state.owner.id
    assert Release.standalone_signin_policy()["revision"] == 1
    refute StandaloneEnrollment.enabled?()
  end

  test "policy expires all older interactive tokens and admits only a new recovery password plus TOTP",
       state do
    old = local_login(state.owner, state.secret)
    other = user_fixture() |> set_password()
    suspended = suspend(other)

    link =
      extract_user_token(fn notify ->
        Accounts.deliver_login_instructions(state.owner, notify)
      end)

    primary = password(state.owner)
    {:ok, challenge} = MFA.begin_login(primary)
    assert {:ok, _} = activate(state.owner.id)
    for token <- [old, state.external], do: refute(Accounts.get_user_by_session_token(token))
    refute Accounts.get_user_by_magic_link_token(link)
    assert {:error, _} = Accounts.magic_link_login_preview(link)
    assert {:error, _} = Accounts.login_user_by_magic_link(link)

    assert {:error, _} =
             Accounts.deliver_login_instructions(state.owner, fn _ ->
               raise "unexpected delivery"
             end)

    assert {:error, _} = MFA.finish_login(state.owner.id, challenge, MFA.code(state.secret))
    refute Accounts.generate_user_session_token(password(state.owner))

    refute Accounts.generate_user_session_token(%{
             password(state.owner)
             | authenticated_method: "passkey"
           })

    assert {:error, :recovery_refused} =
             Release.recover_owner(other.email, "Company sign-in rehearsal")

    {:ok, _} =
      Access.update_user(
        Access.deployment_operator(),
        other.id,
        %{status: "active"},
        suspended.access_version
      )

    refute Accounts.get_user_by_email_and_password(other.email, valid_user_password())

    {stale_token, stale_row} =
      UserToken.build_session_token(%{other | authenticated_method: "password"})

    Repo.insert!(%{stale_row | mfa_verified_at: DateTime.utc_now(:second)})
    refute Accounts.get_user_by_session_token(stale_token)

    enforced = local_login(state.owner, state.secret, 30)
    assert Accounts.get_user_by_session_token(enforced)

    assert {:error, :protected_recovery_owner} =
             Access.update_user(
               Access.deployment_operator(),
               state.owner.id,
               %{status: "suspended"},
               state.owner.access_version
             )

    assert {:error, :protected_recovery_owner} =
             Access.update_user(
               Access.deployment_operator(),
               state.owner.id,
               %{role: "member"},
               state.owner.access_version
             )

    assert {:error, :recovery_refused} =
             Release.recover_owner(state.owner.email, "Recovery factor change", reset_mfa: true)

    assert {:error, :protected_recovery_owner} =
             Release.reset_account_authenticator(state.owner.email, "Owner factor recovery")

    assert {:ok, %{"scope" => "external_accounts"}} =
             Release.configure_standalone_signin(:optional, nil, 1)

    refute Accounts.get_user_by_session_token(enforced)
    assert Accounts.get_user_by_email_and_password(other.email, valid_user_password())
    assert is_nil(Accounts.get_user_by_magic_link_token(link))
  end

  @tag :capture_log
  test "an unreachable issuer keeps company sign-in enforced and the recovery owner admitted",
       state do
    other = suspend(user_fixture() |> set_password())
    _token = local_login(state.owner, state.secret)
    assert {:ok, _} = activate(state.owner.id)

    {:ok, _} =
      Access.update_user(
        Access.deployment_operator(),
        other.id,
        %{status: "active"},
        other.access_version
      )

    # The fixture issuer does not resolve, so discovery fails as in an outage.
    start_supervised!(OIDC.Provider)
    refute OIDC.provider_ready?()
    assert Process.alive?(Process.whereis(:ixway_oidc))

    refute Accounts.get_user_by_email_and_password(other.email, valid_user_password())
    refute Accounts.generate_user_session_token(password(state.owner))

    {:ok, _view, html} = live(build_conn(), "/users/log-in")
    assert html =~ "oidc-login"
    refute html =~ "login_form_password"
    refute html =~ "login_form_magic"
    assert get(build_conn(), "/auth/oidc").status == 503

    {:ok, _view, recovery} = live(build_conn(), "/users/log-in/recovery")
    assert recovery =~ "login_form_password"
    assert Accounts.get_user_by_session_token(local_login(state.owner, state.secret, 30))
  end

  test "new exact external subjects can join as members with the company policy kept active",
       state do
    _token = local_login(state.owner, state.secret)
    assert {:ok, _} = activate(state.owner.id)

    attrs = %{
      account_id: Ecto.UUID.generate(),
      issuer: OIDC.config()[:issuer],
      client_id: OIDC.config()[:client_id],
      subject: Ecto.UUID.generate(),
      email: unique_user_email(),
      policy_revision: 1
    }

    assert {:error, :invalid_input} = Release.admit_company_member(%{attrs | subject: <<0>>})

    assert {:error, :invalid_input} =
             Release.admit_company_member(%{attrs | email: <<255, 64, 98>>})

    assert {:error, :current_company_policy_required} =
             Release.admit_company_member(%{attrs | issuer: "https://unconfigured.invalid"})

    assert {:error, :current_company_policy_required} =
             Release.admit_company_member(%{attrs | policy_revision: 0})

    assert {:error, :identity_unavailable} =
             Release.admit_company_member(%{attrs | email: state.owner.email})

    assert {:error, :identity_unavailable} =
             Release.admit_company_member(%{
               attrs
               | account_id: state.enrolled.id,
                 email: state.enrolled.email,
                 subject: state.broker["subject"]
             })

    assert {:ok, %{user_id: id}} = Release.admit_company_member(attrs)
    assert id == attrs.account_id
    assert {:ok, %{user_id: ^id}} = Release.admit_company_member(attrs)

    assert {:error, :identity_unavailable} =
             Release.admit_company_member(%{attrs | subject: Ecto.UUID.generate()})

    assert {:error, :identity_unavailable} =
             Release.admit_company_member(%{
               attrs
               | account_id: Ecto.UUID.generate(),
                 email: unique_user_email()
             })

    payload = %{
      "subject" => attrs.subject,
      "issuer" => attrs.issuer,
      "client_id" => attrs.client_id
    }

    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")
    assert {:error, _} = OIDC.finish_login(attempt, auth_fixture(payload))
    {token, user} = external_session_fixture(payload, %{"identity_provider" => "company"})
    assert user.id == id and user.role == "member"
    assert {:ok, _} = Release.revoke_standalone_signin(id, user.access_version)
    refute Accounts.get_user_by_session_token(token)
    assert {:error, :identity_unavailable} = Release.admit_company_member(attrs)
    assert Release.standalone_signin_policy()["scope"] == "installation"
  end

  test "a read-only showcase keeps reviewed candidates, policy and admitted accounts unchanged",
       state do
    previous = Application.fetch_env(:ixway, :demo_runtime)

    restore = fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ixway, :demo_runtime, value)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end

    on_exit(restore)
    token = local_login(state.owner, state.secret)
    {user, _} = Accounts.get_user_by_session_token(token)
    scope = Scope.for_user(user)
    {:ok, attempt} = StandaloneEnrollment.begin_login(scope, nil)
    :ok = OIDC.consume_login(attempt, "oidc_step_up")
    auth = %{auth_fixture(binding_payload()) | provider: :oidc_step_up}
    {:ok, _candidate} = StandaloneEnrollment.stage(attempt, auth, scope)

    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    refute StandaloneEnrollment.enabled?()
    assert {:error, _} = StandaloneEnrollment.begin_login(scope, nil)
    assert {:error, _} = StandaloneEnrollment.stage(attempt, auth, scope)
    assert :ok = StandaloneEnrollment.discard(attempt, scope)
    assert {:error, _} = StandaloneEnrollment.confirm(attempt, scope)

    assert %{rows: [[1]]} =
             Repo.query!(
               "SELECT count(*) FROM oidc_login_attempts WHERE token_hash=$1 AND verified_subject IS NOT NULL",
               [:crypto.hash(:sha256, attempt)]
             )

    assert {:error, :forbidden} = activate(state.owner.id)
    assert Release.standalone_signin_policy()["revision"] == 0

    restore.()
    assert {:ok, _} = activate(state.owner.id)

    attrs = %{
      account_id: Ecto.UUID.generate(),
      issuer: OIDC.config()[:issuer],
      client_id: OIDC.config()[:client_id],
      subject: Ecto.UUID.generate(),
      email: unique_user_email(),
      policy_revision: 1
    }

    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    assert {:error, :forbidden} = Release.configure_standalone_signin(:optional, nil, 1)
    assert {:error, :forbidden} = Release.admit_company_member(attrs)
    assert {:error, :forbidden} = Release.revoke_standalone_signin(state.enrolled.id, 1)

    assert {:ok, %{binding_status: "active"}} =
             Release.standalone_signin_status(state.enrolled.id)

    assert is_nil(Accounts.get_user_by_email(attrs.email))
    assert Release.standalone_signin_policy()["revision"] == 1
  end

  defp activate(owner),
    do: on_fixture_clock(fn -> Release.require_company_signin("company", owner, 0) end)

  defp suspend(user) do
    {:ok, suspended} =
      Access.update_user(
        Access.deployment_operator(),
        user.id,
        %{status: "suspended"},
        user.access_version
      )

    suspended
  end

  defp password(user) do
    persisted = Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    %{persisted | authenticated_method: "password", authenticated_at: DateTime.utc_now(:second)}
  end

  defp local_login(user, secret, seconds \\ 0) do
    {:ok, challenge} = MFA.begin_login(password(user))

    {:ok, verified} =
      MFA.finish_login(
        user.id,
        challenge,
        MFA.code(secret, System.system_time(:second) + seconds)
      )

    token = Accounts.generate_user_session_token(verified)
    assert is_binary(token)
    token
  end
end
