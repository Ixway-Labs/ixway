defmodule Ixway.Repo.Migrations.CreateIntelligenceConnectionChecks do
  use Ecto.Migration

  def change do
    create table(:intelligence_connection_checks, primary_key: false) do
      add :source, :string, primary_key: true
      add :feature, :string, primary_key: true
      add :revision, :string, null: false
      add :runtime_id, :uuid, null: false
      add :attempt_id, :uuid, null: false
      add :state, :string, null: false
      add :reason, :string, null: false
      add :checked_at, :utc_datetime_usec, null: false
    end
  end
end
