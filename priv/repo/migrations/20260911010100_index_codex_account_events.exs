defmodule Ixway.Repo.Migrations.IndexCodexAccountEvents do
  use Ecto.Migration

  def change do
    create index(:codex_account_events, [:account_id])
  end
end
