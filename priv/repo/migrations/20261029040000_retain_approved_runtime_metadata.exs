defmodule Ixway.Repo.Migrations.RetainApprovedRuntimeMetadata do
  use Ecto.Migration

  def change do
    alter table(:system_one_judgments) do
      add :runtime_meta, :map, null: false, default: %{}
    end
  end
end
