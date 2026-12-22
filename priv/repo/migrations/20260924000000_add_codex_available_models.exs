defmodule Ixway.Repo.Migrations.AddCodexAvailableModels do
  use Ecto.Migration

  def change do
    alter table(:codex_accounts) do
      add :available_models, {:array, :string}, null: false, default: []
      add :models_checked_at, :bigint
    end
  end
end
