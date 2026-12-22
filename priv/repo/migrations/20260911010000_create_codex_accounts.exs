defmodule Ixway.Repo.Migrations.CreateCodexAccounts do
  use Ecto.Migration

  def change do
    create table(:codex_accounts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :label, :text, null: false
      add :provider_account_id, :text, null: false
      add :state, :text, null: false, default: "pending"
      add :revision, :bigint, null: false, default: 1
      add :credentials, :binary
      add :token_expires_at, :bigint, null: false
      add :policy, :map, null: false
      add :quota, :map, null: false, default: %{}
      add :checked_at, :bigint
      add :claim, :uuid
      add :claim_until, :bigint
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:codex_accounts, [:provider_account_id])

    create table(:codex_account_events) do
      add :account_id, references(:codex_accounts, type: :uuid), null: false
      add :action, :text, null: false
      add :actor_id, :uuid
      add :revision, :bigint, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end
end
