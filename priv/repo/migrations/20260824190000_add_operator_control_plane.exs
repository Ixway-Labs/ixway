defmodule Ixway.Repo.Migrations.AddOperatorControlPlane do
  use Ecto.Migration

  def change do
    create table(:operator_secrets, primary_key: false) do
      add :name, :string, primary_key: true
      add :purpose, :string, null: false
      add :ciphertext, :binary, null: false
      add :nonce, :binary, null: false
      add :tag, :binary, null: false
      add :updated_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      timestamps(type: :utc_datetime)
    end

    create constraint(:operator_secrets, :operator_secrets_purpose,
             check: "purpose IN ('provider', 'export', 'webhook')"
           )

    create table(:operator_secret_changes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :secret_name, :string, null: false
      add :purpose, :string, null: false
      add :action, :string, null: false
      add :changed_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :source, :string, null: false
      timestamps(updated_at: false, type: :utc_datetime)
    end

    create index(:operator_secret_changes, [:secret_name, :inserted_at])
    create index(:operator_secret_changes, [:changed_by_id])

    create table(:operator_operations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :lock_key, :string, null: false
      add :status, :string, null: false
      add :params, :map, null: false, default: %{}
      add :result, :map
      add :error_code, :string
      add :requested_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :started_at, :utc_datetime
      add :finished_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create constraint(:operator_operations, :operator_operations_status,
             check: "status IN ('queued', 'running', 'succeeded', 'failed', 'cancelled')"
           )

    create index(:operator_operations, [:inserted_at])
    create index(:operator_operations, [:requested_by_id])

    create unique_index(:operator_operations, [:lock_key],
             where: "status IN ('queued', 'running')",
             name: :operator_operations_one_active_per_lock
           )
  end
end
