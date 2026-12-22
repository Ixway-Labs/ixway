defmodule Ixway.Repo.Migrations.CreateLocalInferenceRuns do
  use Ecto.Migration

  def change do
    create table(:local_inference_runs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :approved_by_id, references(:users, type: :uuid, on_delete: :restrict), null: false
      add :key_id, references(:virtual_keys, type: :uuid, on_delete: :restrict), null: false
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict), null: false

      add :deployment_id,
          references(:local_inference_deployments, type: :uuid, on_delete: :restrict), null: false

      add :resource_key,
          references(:local_inference_resources, column: :key, type: :text, on_delete: :restrict),
          null: false

      add :resource_generation, :bigint, null: false
      add :actor, :map, null: false
      add :payload, :map, null: false
      add :state, :text, null: false, default: "proposed"
      add :outcomes, :map, null: false, default: %{}
      add :expires_at, :utc_datetime_usec, null: false
      add :started_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    for column <- [:approved_by_id, :key_id, :project_id, :deployment_id, :resource_key],
        do: create(index(:local_inference_runs, [column]))

    create constraint(:local_inference_runs, :local_inference_run_state,
             check:
               "state IN ('proposed','approved','running','completed','incomplete','cancelled')"
           )

    create constraint(:local_inference_runs, :local_inference_run_expiry,
             check:
               "expires_at > inserted_at AND expires_at <= inserted_at + interval '5 minutes'"
           )

    create table(:local_inference_steps, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :run_id, references(:local_inference_runs, type: :uuid, on_delete: :restrict),
        null: false

      add :case_id, :text, null: false
      add :request_digest, :text, null: false
      add :state, :text, null: false, default: "prepared"
      add :gateway_request_id, :uuid
      add :facts, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:local_inference_steps, [:run_id])
    create index(:local_inference_steps, [:gateway_request_id])
  end
end
