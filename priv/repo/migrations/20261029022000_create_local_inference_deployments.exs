defmodule Ixway.Repo.Migrations.CreateLocalInferenceDeployments do
  use Ecto.Migration

  def change do
    create table(:local_inference_deployments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :backend, :text, null: false
      add :model, :text, null: false
      add :deployment_fingerprint, :text, null: false
      add :treatment_fingerprint, :text, null: false
      add :source_revision, :text, null: false
      add :facts, :map, null: false
      add :observed_at, :utc_datetime_usec, null: false
      add :reviewed_at, :utc_datetime_usec
      add :reviewed_by_id, references(:users, type: :uuid, on_delete: :restrict)
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:local_inference_deployments, [:backend, :model, :inserted_at])
    create index(:local_inference_deployments, [:reviewed_by_id])
  end
end
