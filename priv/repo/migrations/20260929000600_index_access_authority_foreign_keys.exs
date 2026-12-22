defmodule Ixway.Repo.Migrations.IndexAccessAuthorityForeignKeys do
  use Ecto.Migration

  def up do
    create index(:account_access_grants, [:project_id])
    create index(:account_invitations, [:project_id])
    create index(:users, [:invitation_id])
    create index(:saved_query_pins, [:saved_query_id])
    create index(:sessions, [:project_id])
    create index(:virtual_keys, [:issued_by_user_id])
    create index(:telemetry_credentials, [:issued_by_user_id])
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade access authority indexes. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
