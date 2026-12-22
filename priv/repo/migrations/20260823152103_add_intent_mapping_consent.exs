defmodule Ixway.Repo.Migrations.AddIntentMappingConsent do
  use Ecto.Migration

  def change do
    alter table(:virtual_keys) do
      add :intent_mapping_patterns, {:array, :string}, null: false, default: []
    end
  end
end
