defmodule Ixway.Repo.Migrations.CreateEfficiencyScanProgress do
  use Ecto.Migration

  def change do
    create table(:efficiency_schedules, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :custodian_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :enabled, :boolean, default: false, null: false
      add :revision, :integer, default: 1, null: false
      add :last_incremental_end, :utc_datetime_usec
      add :last_refresh_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:efficiency_schedules, [:project_id])
    create index(:efficiency_schedules, [:custodian_id])

    create table(:efficiency_scans, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :project_id, references(:projects, type: :binary_id, on_delete: :delete_all),
        null: false

      add :schedule_id,
          references(:efficiency_schedules, type: :binary_id, on_delete: :delete_all)

      add :schedule_revision, :integer
      add :actor, :map, null: false, default: %{}
      add :mode, :text, null: false
      add :status, :text, null: false, default: "pending"
      add :options, :map, null: false, default: %{}
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      add :selection_start, :utc_datetime_usec, null: false
      add :cursor, :map
      add :revision, :integer, null: false, default: 0
      add :pages, :integer, null: false, default: 0
      add :requests, :bigint, null: false, default: 0
      add :positions, :bigint, null: false, default: 0
      add :coverage, :map, null: false, default: %{}
      add :last_error, :text
      add :completed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:efficiency_scans, [:project_id, :inserted_at])
    create index(:efficiency_scans, [:schedule_id])

    create unique_index(:efficiency_scans, [:schedule_id, :mode],
             where: "schedule_id IS NOT NULL AND status IN ('pending', 'running')",
             name: :efficiency_active_scheduled_scan
           )

    create constraint(:efficiency_scans, :efficiency_scan_state,
             check: "status IN ('pending', 'running', 'complete', 'blocked')"
           )

    create constraint(:efficiency_scans, :efficiency_scan_mode,
             check: "mode IN ('manual', 'incremental', 'refresh')"
           )
  end
end
