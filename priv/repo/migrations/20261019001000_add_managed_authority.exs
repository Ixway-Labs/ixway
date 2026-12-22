defmodule Ixway.Repo.Migrations.AddManagedAuthority do
  use Ecto.Migration

  def up do
    create table(:managed_authority_snapshots, primary_key: false) do
      add :installation_id, references(:installation_identity, column: :id, type: :binary_id),
        primary_key: true

      add :epoch, :bigint, null: false
      add :generation, :bigint, null: false
      add :revision, :bigint, null: false
      add :projection_hash, :binary, null: false
      add :issued_at_ms, :bigint, null: false
      add :expires_at_ms, :bigint, null: false
    end

    create table(:managed_authority_principals, primary_key: false) do
      add :binding_id, references(:external_identities, type: :binary_id), primary_key: true
      add :user_id, references(:users, type: :binary_id), null: false
      add :membership_generation, :bigint, null: false
      add :session_epoch, :bigint, null: false
      add :eligible, :boolean, null: false
    end

    create unique_index(:managed_authority_principals, [:user_id])

    create index(:management_receipts, [:inserted_at],
             where: "kind = 'authority.publish'",
             name: :managed_authority_receipt_retention
           )

    execute """
    ALTER TABLE managed_authority_snapshots ADD CONSTRAINT managed_snapshot_bounds CHECK (
      epoch>0 AND generation>0 AND revision>0 AND octet_length(projection_hash)=32
      AND expires_at_ms>issued_at_ms AND expires_at_ms<=issued_at_ms+55000)
    """

    execute """
    ALTER TABLE managed_authority_principals ADD CONSTRAINT managed_principal_bounds
      CHECK(membership_generation>0 AND session_epoch>0)
    """
  end

  def down do
    raise "Authority watermarks and offboarding fences require forward repair or coherent restore"
  end
end
