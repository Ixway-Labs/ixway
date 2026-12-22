defmodule Ixway.Repo.Migrations.AddBatchFairTurns do
  use Ecto.Migration

  def change do
    create table(:inference_batch_turns, primary_key: false) do
      add :key_id, references(:virtual_keys, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :served_at, :utc_datetime_usec, null: false
    end
  end
end
