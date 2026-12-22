defmodule Ixway.Repo.Migrations.AddAccountPasskeys do
  use Ecto.Migration

  def up do
    create table(:account_passkeys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :credential_id, :binary, null: false
      add :public_key, :binary, null: false
      add :name, :text, null: false
      add :sign_count, :bigint, null: false
      add :last_used_at, :utc_datetime
      timestamps(type: :utc_datetime, updated_at: false)
    end

    create unique_index(:account_passkeys, [:credential_id])
    create index(:account_passkeys, [:user_id])

    create constraint(:account_passkeys, :account_passkeys_bounds,
             check:
               "octet_length(credential_id) BETWEEN 1 AND 1023 AND octet_length(public_key) BETWEEN 1 AND 8192 AND length(name) BETWEEN 1 AND 64 AND sign_count BETWEEN 0 AND 4294967295"
           )

    drop constraint(:users_tokens, :users_tokens_authentication_method)

    create constraint(:users_tokens, :users_tokens_authentication_method,
             check: "authenticated_method IN ('legacy','magic_link','password','oidc','passkey')"
           )
  end

  def down, do: raise("Repair account credential state forward.")
end
