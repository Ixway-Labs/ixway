defmodule Ixway.Accounts.PasskeysTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.{Passkey, Passkeys, Scope, UserToken}

  setup do
    user = user_fixture() |> set_password()
    scope = Scope.for_user(user)

    data = %Wax.AuthenticatorData{
      rp_id_hash: <<0::256>>,
      flag_backup_eligible: false,
      flag_credential_backed_up: false,
      flag_attested_credential_data: true,
      flag_extension_data_included: false,
      raw_bytes: <<>>,
      flag_user_present: true,
      flag_user_verified: true,
      sign_count: 0,
      attested_credential_data: %Wax.AttestedCredentialData{
        aaguid: <<0::128>>,
        credential_id: :crypto.strong_rand_bytes(64),
        credential_public_key: %{1 => 2, 3 => -7}
      }
    }

    %{
      user: user,
      scope: scope,
      data: data,
      browser: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    }
  end

  test "device management rechecks the original account session and recovery method", f do
    assert {:error, :reauthenticate} = Passkeys.authorize_change(f.scope, "incorrect")
    assert {:ok, session} = Passkeys.authorize_change(f.scope, valid_user_password())
    assert {:error, _} = Passkeys.register(f.scope, Ecto.UUID.generate(), "Unbound", f.data)
    assert {:ok, device} = Passkeys.register(f.scope, session, "Work laptop", f.data)
    assert [%{id: ^device, name: "Work laptop"}] = Passkeys.list(f.scope)
    assert {:error, _} = Passkeys.register(f.scope, session, "Duplicate", f.data)
    other = Scope.for_user(user_fixture())
    assert Passkeys.list(other) == []
    assert {:error, _} = Passkeys.remove(other, device, nil)
    assert Passkeys.verification_keys(Ecto.UUID.dump!(other.user.id)) == []

    assert [%{id: _, public_key: %{1 => 2}}] =
             Passkeys.verification_keys(Ecto.UUID.dump!(f.user.id))

    Repo.delete!(Repo.get!(UserToken, session))
    assert {:error, _} = Passkeys.remove(f.scope, device, valid_user_password())
    assert Repo.get(Passkey, device)
  end

  test "verified device exchanges belong to one browser and end on removal", f do
    {:ok, device} = Passkeys.register(f.scope, f.scope.auth_session_id, "Laptop", f.data)
    [key] = Passkeys.verification_keys(Ecto.UUID.dump!(f.user.id))
    assert {:error, _} = Passkeys.exchange(key, %{f.data | flag_user_verified: false}, f.browser)
    assert {:ok, proof} = Passkeys.exchange(key, %{f.data | sign_count: 2}, f.browser)
    assert {:error, _} = Passkeys.exchange(key, %{f.data | sign_count: 2}, f.browser)
    assert {:error, _} = Passkeys.consume(String.duplicate("a", 43), proof, & &1.id)
    assert {:ok, id} = Passkeys.consume(f.browser, proof, & &1.id)
    assert id == f.user.id
    assert {:error, _} = Passkeys.consume(f.browser, proof, & &1.id)
    {:ok, pending} = Passkeys.exchange(key, %{f.data | sign_count: 3}, f.browser)
    {:ok, _} = Passkeys.remove(f.scope, device, valid_user_password())
    assert {:error, _} = Passkeys.consume(f.browser, pending, & &1.id)
    assert Passkeys.list(f.scope) == []
    assert Ixway.Accounts.get_user_by_email_and_password(f.user.email, valid_user_password())
  end
end
