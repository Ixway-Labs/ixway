defmodule Ixway.Repo.Migrations.AddIntelligenceInvitationPreference do
  use Ecto.Migration

  def change do
    alter table(:users) do
      add :intelligence_invitation_dismissed, :boolean, null: false, default: false
    end
  end
end
