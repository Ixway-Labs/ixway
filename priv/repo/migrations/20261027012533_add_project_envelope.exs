defmodule Ixway.Repo.Migrations.AddProjectEnvelope do
  use Ecto.Migration

  # ADR-0250: a project is an envelope organization admins set (the models
  # its built profiles may target, pick or build), and its admins choose a
  # default routing profile inside it. Built profiles are rows of their own,
  # projected into the gateway registry off the request path.
  def change do
    alter table(:projects) do
      # NULL is "any model", which is every project before this migration.
      add :allowed_models, {:array, :text}
      add :profile_mode, :text, null: false, default: "pick"
      add :default_intent, :text
    end

    create constraint(:projects, :projects_profile_mode_check,
             check: "profile_mode IN ('pick', 'build')"
           )

    create table(:project_routing_profiles, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :name, :text, null: false
      add :document, :map, null: false
      add :revision, :integer, null: false, default: 1

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:project_routing_profiles, [:name])
    create index(:project_routing_profiles, [:project_id])
  end
end
