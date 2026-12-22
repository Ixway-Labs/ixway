defmodule Ixway.Repo.Migrations.AddNativeBatchExecution do
  use Ecto.Migration

  def change do
    alter table(:inference_batches) do
      add :execution, :map, null: false, default: %{}
      add :native_config, :binary
    end
  end
end
