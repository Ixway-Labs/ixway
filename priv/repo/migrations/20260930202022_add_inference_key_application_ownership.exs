defmodule Ixway.Repo.Migrations.AddInferenceKeyApplicationOwnership do
  use Ecto.Migration

  def up do
    create unique_index(:applications, [:project_id, :id])

    alter table(:virtual_keys) do
      add :application_id, :binary_id
    end

    create index(:virtual_keys, [:application_id])

    execute """
    ALTER TABLE virtual_keys ADD CONSTRAINT virtual_keys_application_project_fkey
    FOREIGN KEY (project_id, application_id) REFERENCES applications(project_id, id)
    ON DELETE RESTRICT;
    """

    create constraint(:virtual_keys, :virtual_keys_application_custody_check,
             check: "application_id IS NULL OR custody_kind = 'service'"
           )

    execute """
    CREATE OR REPLACE FUNCTION virtual_keys_immutable_authority() RETURNS trigger AS $$
    BEGIN
      IF NEW.project_id IS DISTINCT FROM OLD.project_id
         OR NEW.owner_user_id IS DISTINCT FROM OLD.owner_user_id
         OR NEW.application_id IS DISTINCT FROM OLD.application_id
         OR NEW.custody_kind IS DISTINCT FROM OLD.custody_kind
         OR NEW.issued_by_user_id IS DISTINCT FROM OLD.issued_by_user_id THEN
        RAISE EXCEPTION 'credential ownership, application, issuer and project are immutable' USING ERRCODE = '23514';
      END IF;
      IF OLD.status = 'revoked' AND NEW.status <> 'revoked' THEN
        RAISE EXCEPTION 'revoked credentials cannot be reactivated' USING ERRCODE = '23514';
      END IF;
      NEW.credential_version := OLD.credential_version + 1;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade immutable inference application ownership. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
