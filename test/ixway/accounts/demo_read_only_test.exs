defmodule Ixway.Accounts.DemoReadOnlyTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{Admission, MFA, Passkeys, Scope, UserToken}

  setup do
    Ixway.GlobalState.isolate()
    user = user_fixture() |> set_password()
    previous = Application.fetch_env(:ixway, :demo_runtime)

    on_exit(fn ->
      case previous do
        {:ok, runtime} -> Application.put_env(:ixway, :demo_runtime, runtime)
        :error -> Application.delete_env(:ixway, :demo_runtime)
      end
    end)

    %{user: user}
  end

  test "read-only accounts cannot enroll, exchange, or remove passkeys", %{user: user} do
    device = passkey_fixture(user, "Existing device")
    scope = Scope.for_user(user)
    handle = Ecto.UUID.dump!(user.id)
    assert [key] = Passkeys.verification_keys(handle)
    assert key.record_id == device.id
    browser = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    assertion =
      struct(Wax.AuthenticatorData,
        flag_user_present: true,
        flag_user_verified: true,
        sign_count: 1
      )

    assert {:ok, receipt} = Passkeys.exchange(key, assertion, browser)

    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    refute Passkeys.available?()
    assert Passkeys.verification_keys(handle) == []
    assert {:error, :unavailable} = Passkeys.exchange(key, %{assertion | sign_count: 2}, browser)
    assert {:error, :unavailable} = Passkeys.consume(browser, receipt, fn _ -> flunk() end)
    assert {:error, :reauthenticate} = Passkeys.authorize_change(scope, valid_user_password())
    assert {:error, :reauthenticate} = Passkeys.remove(scope, device.id, valid_user_password())
    assert Repo.get!(Accounts.Passkey, device.id)
  end

  test "read-only auth settings refuse email delivery, confirmation, password and MFA changes", %{
    user: user
  } do
    changed =
      Ecto.Changeset.apply_changes(
        Accounts.change_user_email(user, %{email: "readonly-target@example.com"})
      )

    token =
      extract_user_token(
        &Accounts.deliver_user_update_email_instructions(changed, user.email, &1,
          current_password: valid_user_password()
        )
      )

    before_tokens = Repo.all(UserToken)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})

    assert {:error, :forbidden} =
             Accounts.deliver_user_update_email_instructions(changed, user.email, & &1)

    assert {:error, :forbidden} = Accounts.update_user_email(user, token)

    assert {:error, :forbidden} =
             Accounts.update_user_password(user, %{password: "new valid local password"})

    assert {:error, :forbidden} = MFA.begin_enrollment(Access.scope(user), valid_user_password())
    assert {:error, :forbidden} = MFA.confirm_enrollment(Access.scope(user), "123456")
    assert {:error, :forbidden} = Admission.reset_mfa(user.email, "readonly recovery test")
    assert Repo.all(UserToken) == before_tokens
    assert Accounts.get_user!(user.id).email == user.email
    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
  end

  test "read-only registration and pending invitation activation cannot mutate admission" do
    attrs = invited_user_attributes()
    {:ok, pending} = Accounts.register_user(attrs)
    token = extract_user_token(&Accounts.deliver_login_instructions(pending, &1))
    untouched = invited_user_attributes()
    unconfirmed = unconfirmed_user_fixture()
    confirmation = extract_user_token(&Accounts.deliver_login_instructions(unconfirmed, &1))
    users = Repo.all(Accounts.User)
    tokens = Repo.all(UserToken)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})
    assert {:error, :forbidden} = Accounts.register_user(untouched)
    assert {:error, :forbidden} = Accounts.login_user_by_magic_link(token, :accept)
    assert {:error, :forbidden} = Accounts.login_user_by_magic_link(confirmation)
    assert Repo.all(Accounts.User) == users
    assert Repo.all(UserToken) == tokens
  end

  test "read-only login mail refuses before URL generation, token creation or delivery", %{
    user: user
  } do
    tokens = Repo.all(UserToken)
    Application.put_env(:ixway, :demo_runtime, %{read_only: true})

    assert {:error, :forbidden} =
             Accounts.deliver_login_instructions(user, fn _ -> flunk("generated email URL") end)

    assert Repo.all(UserToken) == tokens
  end
end
