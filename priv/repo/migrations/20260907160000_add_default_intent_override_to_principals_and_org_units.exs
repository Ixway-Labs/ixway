defmodule Ixway.Repo.Migrations.AddDefaultIntentOverrideToPrincipalsAndOrgUnits do
  use Ecto.Migration

  # ADR-0090 decision 1: a unit's or principal's `default_intent` may be
  # declared an override, and then it applies to every key beneath it even
  # where a more specific level carries its own default. Default `false` and
  # `NOT NULL`, so an existing deployment keeps ADR-0086's most-specific-wins
  # precedence exactly. Like `default_intent`, the request path never reads
  # these columns — `Ixway.Org.RoutingPolicy` projects the answer into
  # gateway ETS.
  def change do
    alter table(:principals) do
      add :default_intent_override, :boolean, default: false, null: false
    end

    alter table(:org_units) do
      add :default_intent_override, :boolean, default: false, null: false
    end
  end
end
