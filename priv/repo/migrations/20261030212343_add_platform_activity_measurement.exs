defmodule Ixway.Repo.Migrations.AddPlatformActivityMeasurement do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :usage_analytics_opt_out, :boolean, null: false, default: false
    end

    alter table(:account_access_audits) do
      add :event_version, :integer, null: false, default: 1
      add :correlation_id, :uuid
      add :resource_type, :string
      add :occurred_at, :utc_datetime_usec
    end

    create index(:account_access_audits, [:inserted_at, :id])
    create index(:account_access_audits, [:action, :inserted_at, :id])
    create index(:account_access_audits, [:correlation_id])

    alter table(:operator_setting_changes) do
      add :correlation_id, :uuid
    end

    alter table(:operator_secret_changes) do
      add :correlation_id, :uuid
    end

    create index(:operator_setting_changes, [:correlation_id])
    create index(:operator_secret_changes, [:correlation_id])

    create table(:platform_usage_rollups, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :day, :date, null: false
      add :feature, :string, null: false
      add :outcome, :string, null: false
      add :duration_bucket, :string, null: false
      add :destination, :string, null: false
      add :generation, :string, null: false
      add :count, :bigint, null: false
      add :exported_count, :bigint, null: false, default: 0
    end

    create unique_index(
             :platform_usage_rollups,
             [:day, :feature, :outcome, :duration_bucket, :destination, :generation],
             name: :platform_usage_cell
           )

    create index(:platform_usage_rollups, [:destination, :day])

    create constraint(:platform_usage_rollups, :platform_usage_nonnegative,
             check: "count >= 0 AND exported_count >= 0 AND exported_count <= count"
           )
  end
end
