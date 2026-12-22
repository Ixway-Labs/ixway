defmodule Ixway.Repo.Migrations.Stage45Operability do
  use Ecto.Migration

  def change do
    alter table(:virtual_keys) do
      add :rpm_limit, :integer
      add :tpm_limit, :bigint
    end

    create constraint(:virtual_keys, :rpm_limit_positive,
             check: "rpm_limit IS NULL OR rpm_limit > 0"
           )

    create constraint(:virtual_keys, :tpm_limit_positive,
             check: "tpm_limit IS NULL OR tpm_limit > 0"
           )

    create table(:operator_settings, primary_key: false) do
      add :key, :string, primary_key: true
      add :value, :map, null: false
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime)
    end

    create index(:operator_settings, [:updated_by_id])

    create table(:operator_setting_changes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :setting_key, :string, null: false
      add :old_value, :map
      add :new_value, :map
      add :changed_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :source, :string, null: false
      timestamps(updated_at: false, type: :utc_datetime)
    end

    create index(:operator_setting_changes, [:setting_key, :inserted_at])
    create index(:operator_setting_changes, [:changed_by_id])

    create table(:webhook_endpoints, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :url, :string, null: false
      add :secret_env, :string
      add :enabled, :boolean, null: false, default: true
      add :thresholds, {:array, :integer}, null: false, default: [50, 80, 100]
      timestamps(type: :utc_datetime)
    end

    create unique_index(:webhook_endpoints, [:name])

    create table(:webhook_deliveries, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :webhook_endpoint_id,
          references(:webhook_endpoints, type: :binary_id, on_delete: :delete_all),
          null: false

      add :virtual_key_id, references(:virtual_keys, type: :binary_id, on_delete: :delete_all),
        null: false

      add :kind, :string, null: false
      add :window, :string, null: false
      add :threshold, :integer, null: false
      add :payload, :map, null: false
      add :delivered_at, :utc_datetime
      add :attempts, :integer, null: false, default: 0
      add :last_error, :text
      timestamps(type: :utc_datetime)
    end

    create unique_index(
             :webhook_deliveries,
             [:webhook_endpoint_id, :virtual_key_id, :kind, :window, :threshold],
             name: :webhook_deliveries_crossing_once
           )

    create index(:webhook_deliveries, [:virtual_key_id])
  end
end
