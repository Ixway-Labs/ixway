defmodule Ixway.Repo.Migrations.IndexLocalInferenceAuthority do
  use Ecto.Migration

  def change do
    create index(:local_inference_grants, [:project_id])
    create index(:local_inference_grants, [:approved_by_id])
    create index(:local_inference_resources, [:approved_by_id])
  end
end
