defmodule Ixway.Repo.Migrations.CreateRoutingPlansAndInferenceBatches do
  use Ecto.Migration

  def change do
    create table(:routing_plans, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :intent, :text, null: false
      add :document, :map, null: false
      add :valid_until, :utc_datetime, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:routing_plans, [:intent, :inserted_at])

    create table(:inference_batches, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key_id, references(:virtual_keys, type: :binary_id), null: false
      add :idempotency_key, :text, null: false
      add :digest, :text, null: false
      add :credential, :binary
      add :expires_at, :utc_datetime, null: false
      add :cancelled_at, :utc_datetime
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:inference_batches, [:key_id, :idempotency_key])

    create table(:inference_batch_items, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :batch_id, references(:inference_batches, type: :binary_id, on_delete: :delete_all),
        null: false

      add :custom_id, :text, null: false
      add :position, :integer, null: false
      add :state, :text, null: false, default: "pending"
      add :payload, :binary
      add :result, :binary
      add :error, :text
      add :job_id, :bigint
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:inference_batch_items, [:batch_id, :custom_id])
    create index(:inference_batch_items, [:batch_id, :state])
  end
end
