defmodule Ixway.Repo.Migrations.AddBrowserSessionIdlePolicy do
  use Ecto.Migration

  def change do
    alter table(:users_tokens) do
      add :idle_timeout_minutes, :integer
      add :idle_policy_revision, :bigint
    end

    # The latest revision for each preset is enough to apply all subsequent
    # policy reductions to a session. The table has at most five rows.
    create table(:browser_session_idle_fences, primary_key: false) do
      add :minutes, :integer, primary_key: true
      add :revision, :bigint, null: false
    end

    create constraint(:browser_session_idle_fences, :browser_session_idle_fences_preset,
             check: "minutes IN (15, 30, 60, 120, 240)"
           )
  end
end
