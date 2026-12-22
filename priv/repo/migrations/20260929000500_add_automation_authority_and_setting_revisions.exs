defmodule Ixway.Repo.Migrations.AddAutomationAuthorityAndSettingRevisions do
  use Ecto.Migration

  def up do
    create table(:automation_identities, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :text, null: false
      add :token_hash, :binary, null: false
      add :actions, {:array, :text}, null: false
      add :project_ids, {:array, :binary_id}, null: false, default: []
      add :global, :boolean, null: false, default: false
      add :status, :text, null: false, default: "active"
      add :expires_at, :utc_datetime, null: false
      add :revision, :bigint, null: false, default: 1
      timestamps(type: :utc_datetime)
    end

    create unique_index(:automation_identities, [:name])
    create unique_index(:automation_identities, [:token_hash])

    create table(:operator_setting_revisions, primary_key: false) do
      add :key, :text, primary_key: true
      add :revision, :bigint, null: false, default: 1
    end

    execute(
      "INSERT INTO operator_setting_revisions(key, revision) SELECT key, 1 FROM operator_settings",
      "DELETE FROM operator_setting_revisions"
    )
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade automation authority and setting revisions. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
