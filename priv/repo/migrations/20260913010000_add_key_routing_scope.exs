defmodule Ixway.Repo.Migrations.AddKeyRoutingScope do
  use Ecto.Migration

  def change do
    alter table(:virtual_keys) do
      # nil preserves ordinary proxy keys; [] deliberately authorizes no profiles.
      add :allowed_intents, {:array, :text}
    end
  end
end
