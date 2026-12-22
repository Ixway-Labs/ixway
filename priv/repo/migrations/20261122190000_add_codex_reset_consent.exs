defmodule Ixway.Repo.Migrations.AddCodexResetConsent do
  use Ecto.Migration

  def change do
    alter table(:codex_accounts) do
      add :reset_policy, :map, null: false, default: %{}
      add :reset_attempt, :map, null: false, default: %{}
    end
  end
end
