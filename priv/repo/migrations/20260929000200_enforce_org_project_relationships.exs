defmodule Ixway.Repo.Migrations.EnforceOrgProjectRelationships do
  use Ecto.Migration

  def up do
    create unique_index(:principals, [:project_id, :id])
    create unique_index(:org_units, [:project_id, :id])

    alter table(:memberships) do
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict)
    end

    execute """
    UPDATE memberships m SET project_id = p.project_id
    FROM principals p WHERE p.id = m.principal_id
    """

    execute "ALTER TABLE memberships ALTER COLUMN project_id SET NOT NULL"

    # Existing invalid relationships deliberately refuse this migration. They
    # need an operator's attribution decision, not a silent history rewrite.
    execute """
    ALTER TABLE org_units ADD CONSTRAINT org_units_parent_project_fkey
      FOREIGN KEY (project_id, parent_id) REFERENCES org_units(project_id, id)
      ON DELETE RESTRICT
    """

    execute """
    ALTER TABLE principals ADD CONSTRAINT principals_owner_project_fkey
      FOREIGN KEY (project_id, owner_principal_id) REFERENCES principals(project_id, id)
      ON DELETE RESTRICT
    """

    execute """
    ALTER TABLE memberships ADD CONSTRAINT memberships_principal_project_fkey
      FOREIGN KEY (project_id, principal_id) REFERENCES principals(project_id, id)
      ON DELETE CASCADE
    """

    execute """
    ALTER TABLE memberships ADD CONSTRAINT memberships_unit_project_fkey
      FOREIGN KEY (project_id, org_unit_id) REFERENCES org_units(project_id, id)
      ON DELETE RESTRICT
    """

    create constraint(:principals, :principals_owned_service_check,
             check:
               "owner_principal_id IS NULL OR (kind IN ('agent', 'service') AND owner_principal_id <> id)"
           )

    create index(:memberships, [:project_id])
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade project relationship integrity. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
