defmodule Ixway.Repo.Migrations.AddBatchRoutingWorkload do
  use Ecto.Migration

  def change do
    alter table(:inference_batch_items) do
      add :requested_model, :text
    end

    create index(:inference_batch_items, [:state, :requested_model])
    create index(:inference_batches, [:expires_at])
  end
end
