defmodule Ixway.Repo.Migrations.NamespaceReportingIdentities do
  use Ecto.Migration

  def up do
    alter table(:principal_identities) do
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict)
      # A nil key is an explicit project-wide reporting claim. A named key
      # scopes client assertions to the authenticated source that sent them.
      add :source_key_id, :uuid
    end

    execute """
    UPDATE principal_identities i SET project_id = p.project_id
    FROM principals p WHERE p.id = i.principal_id
    """

    execute "ALTER TABLE principal_identities ALTER COLUMN project_id SET NOT NULL"

    execute """
    ALTER TABLE principal_identities ADD CONSTRAINT principal_identities_principal_project_fkey
      FOREIGN KEY (project_id, principal_id) REFERENCES principals(project_id, id)
      ON DELETE CASCADE
    """

    create unique_index(:virtual_keys, [:project_id, :id])

    execute """
    ALTER TABLE principal_identities ADD CONSTRAINT principal_identities_source_key_project_fkey
      FOREIGN KEY (project_id, source_key_id) REFERENCES virtual_keys(project_id, id)
      ON DELETE RESTRICT
    """

    drop index(:principal_identities, [:kind, :value],
           name: :principal_identities_valid_kind_value_idx,
           where: "valid_until IS NULL"
         )

    create unique_index(:principal_identities, [:project_id, :kind, :value],
             name: :principal_identities_valid_project_claim_idx,
             where: "valid_until IS NULL AND source_key_id IS NULL"
           )

    create unique_index(:principal_identities, [:project_id, :source_key_id, :kind, :value],
             name: :principal_identities_valid_source_claim_idx,
             where: "valid_until IS NULL AND source_key_id IS NOT NULL"
           )
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade project and authenticated-source identity namespaces. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
