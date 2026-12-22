defmodule Ixway.Repo.Migrations.CreateLocalInferenceAuthority do
  use Ecto.Migration

  def change do
    create table(:local_inference_resources, primary_key: false) do
      add :key, :text, primary_key: true
      add :approved_by_id, references(:users, type: :binary_id, on_delete: :restrict)
      add :generation, :bigint, null: false, default: 1
      add :owner_node, :text
      add :boot_id, :text
      add :lease_id, :binary_id
      add :state, :text, null: false, default: "closed"
      add :payload, :map, null: false, default: %{}
      add :fenced_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:local_inference_resources, :local_inference_resource_state,
             check: "state IN ('closed', 'leased') AND generation > 0"
           )

    create table(:local_inference_grants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key_id, references(:virtual_keys, type: :binary_id, on_delete: :restrict), null: false
      add :project_id, references(:projects, type: :binary_id, on_delete: :restrict)
      add :approved_by_id, references(:users, type: :binary_id, on_delete: :restrict), null: false

      add :resource_key,
          references(:local_inference_resources, column: :key, type: :text, on_delete: :restrict),
          null: false

      add :resource_generation, :bigint, null: false
      add :payload, :map, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :withdrawn_at, :utc_datetime_usec
      add :withdrawal_reason, :text
      timestamps(updated_at: false, type: :utc_datetime_usec)
    end

    create index(:local_inference_grants, [:key_id, :expires_at])
    create index(:local_inference_grants, [:resource_key])

    create constraint(:local_inference_grants, :local_inference_grant_lifetime,
             check:
               "expires_at > inserted_at AND expires_at <= inserted_at + interval '5 minutes'"
           )
  end
end
