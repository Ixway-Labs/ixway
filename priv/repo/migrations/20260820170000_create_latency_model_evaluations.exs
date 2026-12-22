defmodule Ixway.Repo.Migrations.CreateLatencyModelEvaluations do
  use Ecto.Migration

  def change do
    # Append-only evaluations, not one mutable row per backend. A rejected
    # run is evidence too: it explains why routing fell back to the analytic
    # estimator and prevents an older accepted model from silently surviving
    # a regime where it no longer wins.
    create table(:latency_model_evaluations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :backend_id, :text, null: false
      add :algorithm_version, :text, null: false
      add :feature_schema, {:array, :text}, null: false
      add :model, :map, null: false
      add :window_start, :utc_datetime_usec, null: false
      add :window_end, :utc_datetime_usec, null: false
      add :train_samples, :integer, null: false
      add :test_samples, :integer, null: false
      add :analytic_mape, :float, null: false
      add :learned_mape, :float, null: false
      add :accepted, :boolean, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:latency_model_evaluations, [:backend_id, :inserted_at])
  end
end
