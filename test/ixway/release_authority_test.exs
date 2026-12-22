defmodule Ixway.ReleaseAuthorityTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Execution, Release}
  alias Ixway.Accounts.{AccessAudit, MFA, Scope, User, UserToken}
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Secrets, SecretsCache, SettingsCache}

  test "release bootstrap is one use and returns only account identifiers" do
    # A new installation publishes this setting outside the sandbox transaction.
    on_exit(fn -> SettingsCache.delete("security.require_mfa_for_authority_roles") end)
    email = unique_user_email()

    assert {:ok, %{email: ^email, role: "owner", status: "active"} = result} =
             Release.bootstrap_owner(email)

    assert Enum.sort(Map.keys(result)) == [:access_version, :email, :id, :role, :status]
    assert {:error, :bootstrap_closed} = Release.bootstrap_owner(unique_user_email())
    assert {:error, :bootstrap_closed} = Release.bootstrap_owner(email)
  end

  test "bootstrap validation does not return a changeset or secret-bearing account" do
    assert {:error, :invalid_input} = Release.bootstrap_owner("invalid-address")
  end

  test "ordinary release recovery preserves factors and requires an audit reason" do
    user = user_fixture(%{role: "member", status: "active"})
    encrypted = MFA.encrypt(<<1, 2, 3>>, user.id)
    Repo.update!(Ecto.Changeset.change(user, status: "suspended", totp_secret: encrypted))

    assert {:error, :recovery_refused} = Release.recover_owner(user.email, "short")
    assert Repo.get!(User, user.id).status == "suspended"

    assert {:ok, %{role: "owner", status: "active"} = result} =
             Release.recover_owner(user.email, "Owner lost account access")

    assert Enum.sort(Map.keys(result)) == [:access_version, :email, :id, :role, :status]
    assert Repo.get!(User, user.id).totp_secret == encrypted
    assert Repo.exists?(from a in AccessAudit, where: a.action == "owner.recover")
  end

  test "explicit release factor reset revokes every session and requires new assurance" do
    user = user_fixture(%{role: "member"})

    Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(<<1>>, user.id)))

    old_token = Accounts.generate_user_session_token(user)
    old_scope = Access.scope(user)

    assert {:ok, result} =
             Release.recover_owner(user.email, "Lost authenticator during device replacement",
               reset_mfa: true
             )

    refute Map.has_key?(result, :totp_secret)
    assert Repo.get!(User, user.id).totp_secret == nil
    refute Repo.exists?(from t in UserToken, where: t.user_id == ^user.id)
    assert Accounts.get_user_by_session_token(old_token) == nil
    refute Access.current(old_scope)
    assert Repo.exists?(from a in AccessAudit, where: a.action == "mfa.recover")
  end

  test "factor recovery preserves the member, active grants and unrelated credentials" do
    member = user_fixture(%{role: "member"})
    owner = user_fixture(%{role: "owner"})
    {:ok, project} = Execution.create_project(%{name: "Recovery", slug: "recover-factor"})

    {:ok, grant} =
      Access.put_grant(Scope.for_user(owner), member.id, %{
        project_id: project.id,
        role: "analyst",
        content_read: true
      })

    member = member |> Repo.reload!() |> authenticated_fixture()
    Repo.update!(Ecto.Changeset.change(member, totp_secret: MFA.encrypt(<<1>>, member.id)))
    token = Repo.get!(UserToken, member.auth_session_id).token

    {:ok, _, mcp} =
      Tokens.create(
        Scope.for_user(member),
        %{name: "Member tool", scopes: ["self:read"], all_projects: true}
      )

    assert {:ok, _} = Tokens.authenticate(mcp)

    assert {:ok, %{role: "member", status: "active"} = result} =
             Release.reset_account_authenticator(
               member.email,
               "Verified member reported a lost factor"
             )

    assert Map.keys(result) |> Enum.sort() == [:access_version, :email, :id, :role, :status]

    assert {:error, :not_enrolled} =
             Release.reset_account_authenticator(member.email, "Retry after device replacement")

    assert Repo.reload!(member).access_version == result.access_version
    assert Repo.reload!(grant) == grant
    assert Repo.reload!(owner).role == "owner"
    refute Repo.reload!(member).totp_secret
    refute Accounts.get_user_by_session_token(token)
    assert Tokens.authenticate(mcp) == :error

    assert Repo.exists?(
             from a in AccessAudit,
               where: a.resource_id == ^member.id and a.action == "mfa.recover"
           )
  end

  test "factor reset refuses unknown, inactive and external accounts" do
    assert {:error, :not_found} =
             Release.reset_account_authenticator(unique_user_email(), "Confirmed factor loss")

    suspended = unconfirmed_user_fixture(%{role: "member", status: "suspended"})

    external =
      Repo.insert!(%User{
        email: unique_user_email(),
        role: "member",
        status: "active",
        identity_source: "external"
      })

    for user <- [suspended, external] do
      assert {:error, :not_found} =
               Release.reset_account_authenticator(user.email, "Verified factor loss")

      assert Repo.reload!(user).access_version == user.access_version
    end
  end

  test "release automation validates input, limits output and revokes by revision" do
    expiry = DateTime.utc_now(:second) |> DateTime.add(3600) |> DateTime.to_iso8601()

    assert {:error, :invalid_input} =
             Release.provision_automation("invalid", ["unknown_permission"], [], expiry)

    assert {:error, :invalid_format} =
             Release.provision_automation("invalid", ["query_read"], [], "not a timestamp")

    assert {:ok, %{id: id, revision: 1} = result, token} =
             Release.provision_automation("release-read", ["query_read"], [], expiry)

    refute Map.has_key?(result, :token_hash)
    assert Ixway.Automation.authenticate(token)
    assert {:error, :stale_version} = Release.revoke_automation(id, 0)
    assert {:ok, %{status: "revoked", revision: 2}} = Release.revoke_automation(id, 1)
    refute Ixway.Automation.authenticate(token)
  end

  test "release encryption inventory exposes only custody metadata" do
    on_exit(fn -> SecretsCache.delete("release-inventory") end)

    assert {:ok, _} =
             Secrets.put(%{
               name: "release-inventory",
               purpose: "provider",
               credential: "private"
             })

    inventory = Release.encryption_inventory()
    assert Enum.any?(inventory, &(&1.store == "operator_secrets" and &1.count == 1))

    for row <- inventory,
        do: assert(Enum.sort(Map.keys(row)) == [:count, :field, :key_id, :store])

    assert {:ok, 0} = Release.rotate_encryption()
  end
end
