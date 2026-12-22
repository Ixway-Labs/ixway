defmodule Ixway.Repo.Migrations.IndexActiveBatchItems do
  use Ecto.Migration

  def change do
    create index(:inference_batch_items, [:state, :batch_id],
             name: :inference_batch_items_active,
             where: "state IN ('pending', 'running')"
           )
  end
end
