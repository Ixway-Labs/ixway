defmodule Ixway.Repo.Migrations.AddSecretEncryptionKeyId do
  use Ecto.Migration

  def up do
    alter table(:operator_secrets) do
      add :encryption_key_id, :text
    end
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade durable encryption key metadata. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
