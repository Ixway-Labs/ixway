defmodule Ixway.Repo.Migrations.AddTariffsSchedulingAndAllocations do
  use Ecto.Migration

  def change do
    create table(:routing_control_state, primary_key: false) do
      add :id, :text, primary_key: true
      add :document, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create table(:routing_tariff_imports, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :source, :text, null: false
      add :digest, :text, null: false
      add :document, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:routing_tariff_imports, [:source, :inserted_at])

    alter table(:inference_batch_items) do
      add :scheduled_at, :utc_datetime
      add :schedule, :map
    end

    create index(:inference_batch_items, [:scheduled_at], where: "state = 'pending'")
  end
end
