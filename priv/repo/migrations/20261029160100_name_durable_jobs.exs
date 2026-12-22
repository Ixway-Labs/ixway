defmodule Ixway.Repo.Migrations.NameDurableJobs do
  use Ecto.Migration

  def change do
    alter table(:inference_batches) do
      add :name, :string, size: 128
    end
  end
end
