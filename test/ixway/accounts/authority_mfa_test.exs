defmodule Ixway.Accounts.AuthorityMFATest do
  @moduledoc """
  `security.require_mfa_for_authority_roles`: off for an existing
  organization, on for a new installation, and while on an owner, operator or
  security administrator cannot act on a password sign-in alone.
  """

  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.{Admission, Assurance, MFA, Scope, UserToken}
  alias Ixway.Operator.{Settings, SettingsCache}

  @key "security.require_mfa_for_authority_roles"

  @all "security.require_mfa_for_all_roles"

  setup do
    SettingsCache.delete(@key)
    on_exit(fn -> Enum.each([@key, @all], &SettingsCache.delete/1) end)
    :ok
  end

  # A recent password sign-in with no authenticator verified.
  defp password_only(role) do
    user = user_fixture(%{role: role}) |> set_password()

    Repo.update_all(from(t in UserToken, where: t.user_id == ^user.id),
      set: [mfa_verified_at: nil, authenticated_method: "password"]
    )

    user |> Scope.for_user() |> Access.current()
  end

  test "off by default: an authority role acts on a password sign-in, as before" do
    refute Settings.value!(@key)
    refute Assurance.policy().authority_mfa
    assert Access.assured?(password_only("owner"))
  end

  test "on: authority roles need an authenticator; other roles do not" do
    assert {:ok, _} = Settings.put(@key, true)

    for role <- ~w(owner operator security_admin) do
      scope = password_only(role)
      refute Access.assured?(scope), role
      refute Access.allowed?(scope, :access_manage)
    end

    assert Access.assured?(password_only("member"))
  end

  test "the all-role policy covers every local role and locks the narrower setting" do
    assert {:ok, _} = Settings.put(@all, true)
    policy = Assurance.policy()
    assert policy.authority_mfa

    for role <- Access.roles() do
      scope = password_only(role)
      assert Assurance.needs_enrollment?(scope)
      refute Assurance.assured?(scope, :prod, policy), role
      refute Assurance.assured?(scope, :dev, policy), role
    end

    assert {:error, _} = Settings.put(@key, false)
    assert {:error, _} = Settings.reset(@key)
    assert {:ok, _} = Settings.put(@all, false)
    refute Assurance.policy().authority_mfa

    assert {:ok, _} = Settings.put(@key, true)
    assert {:ok, _} = Settings.put(@all, true)
    assert {:ok, _} = Settings.reset(@all)
    assert Assurance.policy().authority_mfa
    assert Access.assured?(password_only("member"))
  end

  test "on: an authority role without an authenticator may still enroll one" do
    assert {:ok, _} = Settings.put(@key, true)
    scope = password_only("owner")

    assert {:ok, %{secret: _}} = MFA.begin_enrollment(scope, valid_user_password())
  end

  test "authority_mfa?/2 names the roles it holds" do
    on = %{mode: :fixed, window: 600, ceiling: 600, authority_mfa: true}

    assert Assurance.authority_mfa?("owner", on)
    assert Assurance.authority_mfa?("security_admin", on)
    refute Assurance.authority_mfa?("finance", on)
    refute Assurance.authority_mfa?("owner", Map.delete(on, :authority_mfa))
  end

  test "release bootstrap leaves optional or explicitly required authenticator policy intact" do
    assert {:ok, _owner} = Ixway.Release.bootstrap_owner(unique_user_email())
    refute Settings.value!(@key)
    {:ok, _} = Settings.put(@key, true)

    Repo.delete_all(Ixway.Accounts.AccessAudit)
    Repo.update_all(Ixway.Accounts.User, set: [role: "member"])

    assert {:ok, _owner} = Admission.bootstrap_owner(unique_user_email(), new_installation: true)
    assert Settings.value!(@key)
  end
end
