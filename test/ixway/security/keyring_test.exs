defmodule Ixway.Security.KeyringTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  alias Ixway.Accounts.{MFA, User, UserToken}
  alias Ixway.Batches.{Batch, Cipher, Item}
  alias Ixway.Codex.Account
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Secret, Secrets, SecretsCache}
  alias Ixway.Security.{Keyring, Rotation}

  setup do
    keyring = Application.fetch_env!(:ixway, :encryption_keyring)
    endpoint = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)

    on_exit(fn ->
      Application.put_env(:ixway, :encryption_keyring, keyring)
      Application.put_env(:ixway, IxwayWeb.Endpoint, endpoint)
      SecretsCache.delete("rotation-provider")
    end)

    %{keyring: keyring, endpoint: endpoint}
  end

  test "new writes require an independent key, and do not fall back to the cookie root" do
    Application.delete_env(:ixway, :encryption_keyring)
    assert {:error, :encryption_key_unavailable} = Keyring.require_key()
    assert_raise ArgumentError, fn -> Cipher.seal("secret", "context") end

    assert {:error, :encryption_key_unavailable} =
             Secrets.put(%{name: "rotation-provider", purpose: "provider", credential: "secret"})

    assert Repo.get(Secret, "rotation-provider") == nil
  end

  test "ciphertext binds row, purpose, version and key ID even when key aliases share material",
       ctx do
    original = Cipher.seal(%{"credential" => "private-value"}, "row:purpose")
    assert {:ok, %{"credential" => "private-value"}} = Cipher.open(original, "row:purpose")
    assert {:error, :invalid_ciphertext} = Cipher.open(original, "other:purpose")
    assert {:error, :invalid_ciphertext} = Cipher.open(original, "row:other")
    <<2, len, _id::binary-size(len), rest::binary>> = original
    key = ctx.keyring[:keys][ctx.keyring[:current]]

    Application.put_env(:ixway, :encryption_keyring,
      current: "alias-v1",
      keys: Map.put(ctx.keyring[:keys], "alias-v1", key)
    )

    forged = <<2, 8, "alias-v1", rest::binary>>
    assert {:error, :invalid_ciphertext} = Cipher.open(forged, "row:purpose")

    # Rotating browser signing material cannot make independently encrypted
    # durable work unreadable.
    Application.put_env(
      :ixway,
      IxwayWeb.Endpoint,
      Keyword.put(ctx.endpoint, :secret_key_base, String.duplicate("x", 64))
    )

    assert {:ok, %{"credential" => "private-value"}} = Cipher.open(original, "row:purpose")

    tampered =
      binary_part(original, 0, byte_size(original) - 1) <>
        <<Bitwise.bxor(:binary.last(original), 1)>>

    refute match?({:ok, _}, Cipher.open(tampered, "row:purpose"))
  end

  test "legacy ciphertext is readable only while legacy reads remain explicitly enabled", ctx do
    root = ctx.endpoint[:secret_key_base]
    key = :crypto.hash(:sha256, [root, "ixway/batches/v1"])
    nonce = :crypto.strong_rand_bytes(12)

    {encrypted, tag} =
      :crypto.crypto_one_time_aead(
        :aes_256_gcm,
        key,
        nonce,
        Jason.encode!("legacy-private"),
        "legacy-row",
        true
      )

    bytes = <<1, nonce::binary, tag::binary, encrypted::binary>>
    assert Cipher.key_id(bytes) == "legacy"
    assert {:ok, "legacy-private"} = Cipher.open(bytes, "legacy-row")

    Application.put_env(
      :ixway,
      :encryption_keyring,
      Keyword.put(ctx.keyring, :allow_legacy_reads, false)
    )

    assert {:error, :invalid_ciphertext} = Cipher.open(bytes, "legacy-row")
  end

  test "inventory and resumable rotation cover secrets, batches, Codex and all TOTP ciphertext",
       ctx do
    old_id = ctx.keyring[:current]

    {:ok, _} =
      Secrets.put(%{
        name: "rotation-provider",
        purpose: "provider",
        credential: "private-provider"
      })

    {:ok, key, _token} = Keys.create_key(%{name: "rotation-key"})
    batch_id = Ecto.UUID.generate()

    batch =
      Repo.insert!(%Batch{
        id: batch_id,
        key_id: key.id,
        idempotency_key: "rotation",
        digest: "digest",
        credential: Cipher.seal("private-key", batch_id <> ":credential"),
        native_config: Cipher.seal(%{"private" => "config"}, batch_id <> ":native_config"),
        expires_at: DateTime.add(DateTime.utc_now(:second), 300)
      })

    item_id = Ecto.UUID.generate()

    item =
      Repo.insert!(%Item{
        id: item_id,
        batch_id: batch.id,
        custom_id: "item",
        position: 0,
        payload: Cipher.seal(%{"private" => "input"}, item_id <> ":payload"),
        result: Cipher.seal(%{"private" => "output"}, item_id <> ":result")
      })

    account_id = Ecto.UUID.generate()

    account =
      Repo.insert!(%Account{
        id: account_id,
        label: "Rotation",
        provider_account_id: "rotation",
        policy: %{},
        token_expires_at: System.system_time(:second) + 300,
        credentials: Cipher.seal(%{"private" => "oauth"}, "ixway/codex/account/" <> account_id)
      })

    user = user_fixture()
    factor = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(factor, user.id)))

    enrollment =
      Repo.insert!(%UserToken{
        user_id: user.id,
        context: "totp_enrollment",
        token: MFA.encrypt(factor, user.id)
      })

    ordinary =
      Repo.insert!(%UserToken{
        user_id: user.id,
        context: "session",
        token: :crypto.strong_rand_bytes(32)
      })

    inventory = Rotation.inventory()
    assert Enum.sum(Enum.map(inventory, & &1.count)) == 8
    assert Enum.all?(inventory, &(&1.key_id == old_id))
    refute inspect(inventory) =~ "private-provider"

    Application.put_env(:ixway, :encryption_keyring,
      current: "rotation-v2",
      keys: Map.put(ctx.keyring[:keys], "rotation-v2", :crypto.strong_rand_bytes(32))
    )

    assert {:ok, 6} = Rotation.rotate()
    assert {:ok, 0} = Rotation.rotate()
    assert Enum.all?(Rotation.inventory(), &(&1.key_id == "rotation-v2"))
    new_config = Application.fetch_env!(:ixway, :encryption_keyring)

    Application.put_env(
      :ixway,
      :encryption_keyring,
      Keyword.put(new_config, :keys, Map.delete(new_config[:keys], old_id))
    )

    assert {:ok, "private-provider"} = Secrets.decrypt(Repo.get!(Secret, "rotation-provider"))

    assert {:ok, "private-key"} =
             Cipher.open(Repo.get!(Batch, batch.id).credential, batch.id <> ":credential")

    assert {:ok, %{"private" => "output"}} =
             Cipher.open(Repo.get!(Item, item.id).result, item.id <> ":result")

    assert {:ok, %{"private" => "oauth"}} =
             Cipher.open(
               Repo.get!(Account, account.id).credentials,
               "ixway/codex/account/" <> account.id
             )

    assert {:ok, ^factor} = MFA.decrypt(Repo.get!(User, user.id).totp_secret, user.id)
    assert {:ok, ^factor} = MFA.decrypt(Repo.get!(UserToken, enrollment.id).token, user.id)
    assert Repo.get!(UserToken, ordinary.id).token == ordinary.token
  end

  test "an unreadable encrypted row refuses rotation without reporting its bytes", ctx do
    Repo.insert!(%Secret{
      name: "rotation-provider",
      purpose: "provider",
      ciphertext: "secret-corrupt",
      nonce: <<0::96>>,
      tag: <<0::128>>,
      encryption_key_id: ctx.keyring[:current]
    })

    assert {:error,
            %{store: "operator_secrets", field: "ciphertext", reason: :invalid_ciphertext}} =
             Rotation.rotate()
  end
end
