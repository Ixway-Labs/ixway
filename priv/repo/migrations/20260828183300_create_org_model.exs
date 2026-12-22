defmodule Ixway.Repo.Migrations.CreateOrgModel do
  use Ecto.Migration

  # The principal / org-unit / identity model. Everything here is
  # administered off the request path; nothing in the gateway reads these
  # tables. `sessions.harness` rides along as the one derived column both
  # this model and outputs want, and `sessions.account_uuid` / `device_id` —
  # reserved since the sessions table was created but never written — start
  # being written by `Ixway.Observe.Identity.open/1` from this migration on;
  # `mix ixway.org.backfill` fills history.

  def up do
    # A gist exclusion over (uuid =, range &&) needs the btree operator
    # classes for uuid. Trusted extension since Postgres 13, so the database
    # owner can create it without superuser.
    execute "CREATE EXTENSION IF NOT EXISTS btree_gist"

    create table(:principals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict), null: false
      add :kind, :text, null: false
      add :display_name, :text, null: false
      add :external_ref, :text
      add :owner_principal_id, references(:principals, type: :uuid, on_delete: :nilify_all)
      add :status, :text, null: false, default: "active"
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:principals, :principals_kind_check,
             check: "kind IN ('human', 'agent', 'service')"
           )

    create constraint(:principals, :principals_status_check,
             check: "status IN ('active', 'retired')"
           )

    create index(:principals, [:project_id])
    create index(:principals, [:owner_principal_id])

    create table(:org_units, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :project_id, references(:projects, type: :uuid, on_delete: :restrict), null: false
      add :parent_id, references(:org_units, type: :uuid, on_delete: :restrict)
      add :kind, :text, null: false, default: "custom"
      add :name, :text, null: false
      add :path, :text, null: false
      add :status, :text, null: false, default: "active"
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:org_units, :org_units_kind_check,
             check: "kind IN ('org', 'department', 'team', 'custom')"
           )

    create constraint(:org_units, :org_units_status_check,
             check: "status IN ('active', 'retired')"
           )

    create unique_index(:org_units, [:project_id, :path])
    create index(:org_units, [:parent_id])

    create table(:memberships, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :principal_id, references(:principals, type: :uuid, on_delete: :delete_all), null: false

      add :org_unit_id, references(:org_units, type: :uuid, on_delete: :restrict), null: false
      add :valid_from, :timestamptz, null: false
      add :valid_until, :timestamptz
      add :primary, :boolean, null: false, default: true
      timestamps(type: :utc_datetime_usec)
    end

    create index(:memberships, [:principal_id])
    create index(:memberships, [:org_unit_id])

    # One primary unit per principal at any instant. A range, not a partial
    # unique index on `valid_until IS NULL`: a re-dated membership can overlap
    # a closed one, and that is the case a unique index cannot see.
    execute """
    ALTER TABLE memberships ADD CONSTRAINT memberships_one_primary_at_a_time
      EXCLUDE USING gist (
        principal_id WITH =,
        tstzrange(valid_from, valid_until, '[)') WITH &&
      ) WHERE ("primary")
    """

    create table(:principal_identities, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :principal_id, references(:principals, type: :uuid, on_delete: :delete_all), null: false

      add :kind, :text, null: false
      add :value, :text, null: false
      add :source, :text, null: false
      add :valid_from, :timestamptz, null: false
      add :valid_until, :timestamptz
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:principal_identities, :principal_identities_kind_check,
             check:
               "kind IN ('virtual_key', 'account_uuid', 'asserted_user', 'application', 'device')"
           )

    create constraint(:principal_identities, :principal_identities_source_check,
             check: "source IN ('manual', 'key_default', 'scim', 'naming_rule')"
           )

    create unique_index(:principal_identities, [:kind, :value],
             where: "valid_until IS NULL",
             name: :principal_identities_valid_kind_value_idx
           )

    create index(:principal_identities, [:principal_id])

    alter table(:sessions) do
      add :harness, :text
    end
  end

  def down do
    alter table(:sessions) do
      remove :harness
    end

    drop table(:principal_identities)
    drop table(:memberships)
    drop table(:org_units)
    drop table(:principals)
    # The extension stays: dropping it would also drop any other operator
    # object that came to depend on it.
  end
end
