defmodule Ixway.Repo.Migrations.AddCodexSyncRecovery do
  use Ecto.Migration

  def change do
    alter table(:codex_accounts) do
      add :claim_stage, :text
      add :last_sync_error, :map, null: false, default: %{}
    end

    alter table(:codex_account_events) do
      add :details, :map, null: false, default: %{}
    end
  end
end
