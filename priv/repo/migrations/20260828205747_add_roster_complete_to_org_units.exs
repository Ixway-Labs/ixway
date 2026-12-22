defmodule Ixway.Repo.Migrations.AddRosterCompleteToOrgUnits do
  use Ecto.Migration

  # Adoption ("active members / members") is only honest when every member
  # exists as a principal, including the people who never use AI. The
  # operator states that per unit; `/workforce` shows adoption only where it
  # is stated.
  def change do
    alter table(:org_units) do
      add :roster_complete, :boolean, null: false, default: false
    end
  end
end
