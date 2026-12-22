defmodule Ixway.Repo.Migrations.AddBatchQueueControls do
  use Ecto.Migration

  def change do
    alter table(:inference_batches) do
      add :queue_policy, :map, null: false, default: %{}
      add :collection_key, :string
      add :collect_until, :utc_datetime_usec
      add :released_at, :utc_datetime_usec
      add :paused_at, :utc_datetime_usec
      add :dispatch_now_at, :utc_datetime_usec
    end

    create index(:inference_batches, [:collection_key],
             where: "collection_key IS NOT NULL AND released_at IS NULL AND cancelled_at IS NULL"
           )
  end
end
