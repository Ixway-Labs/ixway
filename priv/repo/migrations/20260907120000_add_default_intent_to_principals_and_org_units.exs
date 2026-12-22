defmodule Ixway.Repo.Migrations.AddDefaultIntentToPrincipalsAndOrgUnits do
  use Ecto.Migration

  # ADR-0086 decision 3: a routing default on a principal and on a unit, with
  # exactly the semantics of `virtual_keys.default_intent` — a bare intent
  # name, nil when unset, not validated against configured intents here
  # because intents are reloadable config. The request path never reads
  # these columns; `Ixway.Org.RoutingPolicy` projects them into gateway ETS.
  def change do
    alter table(:principals) do
      add :default_intent, :text
    end

    alter table(:org_units) do
      add :default_intent, :text
    end
  end
end
