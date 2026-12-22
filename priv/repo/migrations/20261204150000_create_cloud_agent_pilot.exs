defmodule Ixway.Repo.Migrations.CreateCloudAgentPilot do
  use Ecto.Migration

  def change do
    create table(:cloud_agent_connections, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :owner_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :provider_user_id, :bigint, null: false
      add :repository, :string, null: false
      add :starting_ref, :string, null: false
      add :model, :string, null: false
      add :credential, :binary
      add :revision, :integer, null: false, default: 1
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:cloud_agent_connections, :cloud_agent_connections_singleton,
             check: "id = '00000000-0000-0000-0000-000000000001'"
           )

    create index(:cloud_agent_connections, [:owner_id])
    create index(:cloud_agent_connections, [:project_id])

    create table(:cloud_agent_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :connection_id,
          references(:cloud_agent_connections, type: :binary_id, on_delete: :delete_all),
          null: false

      add :connection_revision, :integer, null: false
      add :session_id, :binary_id
      add :state, :string, null: false
      add :remote_status, :string
      add :run_id, :string
      add :event_cursor, :string
      add :prompt, :binary
      add :usage, :map
      add :reason, :string
      add :cancel_requested_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:cloud_agent_runs, [:connection_id, :inserted_at])
  end
end
