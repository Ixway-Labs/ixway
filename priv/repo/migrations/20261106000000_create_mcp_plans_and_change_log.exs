defmodule Ixway.Repo.Migrations.CreateMcpPlansAndChangeLog do
  use Ecto.Migration

  # ADR-0281 decision 5:
  # - mcp_plans: saved plans that a harness proposes and a person approves in
  #   the browser.
  # - mcp_credential_entries: single-use pages where a person pastes a provider
  #   key.
  # - configuration_changes: the change log for objects that had none
  #   (projects, envelopes, project profiles, keys, prices).
  # The existing setting and secret change logs gain the plan that applied
  # them.
  def up do
    create table(:mcp_plans, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :restrict), null: false
      add :token_id, references(:mcp_tokens, type: :binary_id, on_delete: :restrict), null: false
      add :token_revision, :bigint, null: false
      add :client, :text
      add :title, :text, null: false
      add :tier, :integer, null: false
      add :operations, {:array, :map}, null: false
      add :digest, :text, null: false
      add :status, :text, null: false, default: "proposed"
      add :expires_at, :utc_datetime, null: false
      add :decided_at, :utc_datetime
      add :decided_by_id, references(:users, type: :binary_id, on_delete: :restrict)
      add :outcome, :map
      timestamps(type: :utc_datetime)
    end

    create index(:mcp_plans, [:user_id, :status, :inserted_at])
    create index(:mcp_plans, [:status, :expires_at])
    create index(:mcp_plans, [:token_id])
    create index(:mcp_plans, [:decided_by_id])

    create constraint(:mcp_plans, :mcp_plan_status_valid,
             check: "status IN ('proposed', 'applied', 'rejected', 'expired', 'failed')"
           )

    create constraint(:mcp_plans, :mcp_plan_tier_valid, check: "tier IN (1, 2)")
    create constraint(:mcp_plans, :mcp_plan_expiry_finite, check: "isfinite(expires_at)")

    create constraint(:mcp_plans, :mcp_plan_operations_present,
             check: "cardinality(operations) > 0"
           )

    create constraint(:mcp_plans, :mcp_plan_decision_consistent,
             check: "(status = 'proposed') = (decided_at IS NULL)"
           )

    execute("""
    CREATE FUNCTION ixway_protect_mcp_plan() RETURNS trigger AS $$
    BEGIN
      IF NEW.user_id IS DISTINCT FROM OLD.user_id OR
         NEW.token_id IS DISTINCT FROM OLD.token_id OR
         NEW.operations IS DISTINCT FROM OLD.operations OR
         NEW.digest IS DISTINCT FROM OLD.digest THEN
        RAISE EXCEPTION 'A saved MCP plan is immutable; propose a new plan'
          USING ERRCODE = '23514';
      END IF;
      IF OLD.status <> 'proposed' THEN
        RAISE EXCEPTION 'A decided MCP plan cannot change' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER mcp_plans_protect BEFORE UPDATE ON mcp_plans
    FOR EACH ROW EXECUTE FUNCTION ixway_protect_mcp_plan();
    """)

    create table(:mcp_credential_entries, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :restrict), null: false
      add :token_id, references(:mcp_tokens, type: :binary_id, on_delete: :restrict), null: false
      add :entry_hash, :binary, null: false
      add :secret_name, :text, null: false
      add :purpose, :text, null: false
      add :label, :text, null: false
      add :expires_at, :utc_datetime, null: false
      add :consumed_at, :utc_datetime
      add :revoked_at, :utc_datetime
      timestamps(type: :utc_datetime)
    end

    create unique_index(:mcp_credential_entries, [:entry_hash])
    create index(:mcp_credential_entries, [:user_id, :inserted_at])
    create index(:mcp_credential_entries, [:token_id])

    create constraint(:mcp_credential_entries, :mcp_credential_entry_hash_valid,
             check: "octet_length(entry_hash) = 32"
           )

    create constraint(:mcp_credential_entries, :mcp_credential_entry_expiry_finite,
             check: "isfinite(expires_at)"
           )

    create constraint(:mcp_credential_entries, :mcp_credential_entry_closed_once,
             check: "consumed_at IS NULL OR revoked_at IS NULL"
           )

    create table(:configuration_changes, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :subject_type, :text, null: false
      add :subject_id, :text, null: false
      add :project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)
      add :action, :text, null: false
      add :before, :map
      add :after, :map
      add :source, :text, null: false
      add :correlation_id, :binary_id
      add :plan_id, references(:mcp_plans, type: :binary_id, on_delete: :restrict)
      add :changed_by_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      # Microseconds keep one plan's changes in the order they were made.
      timestamps(updated_at: false, type: :utc_datetime_usec)
    end

    create index(:configuration_changes, [:inserted_at])
    create index(:configuration_changes, [:subject_type, :subject_id, :inserted_at])
    create index(:configuration_changes, [:project_id, :inserted_at])
    create index(:configuration_changes, [:plan_id])
    create index(:configuration_changes, [:correlation_id])
    create index(:configuration_changes, [:changed_by_id])

    create constraint(:configuration_changes, :configuration_change_subject_valid,
             check:
               "subject_type IN ('project', 'project_envelope', 'project_profile', 'key', 'price', 'price_seed', 'routing_policy')"
           )

    execute("""
    CREATE FUNCTION ixway_configuration_changes_append_only() RETURNS trigger AS $$
    BEGIN
      -- Deleting a project or a person clears the link (ON DELETE SET NULL);
      -- nothing else about a recorded change may be rewritten.
      IF (NEW.project_id IS NULL OR NEW.project_id IS NOT DISTINCT FROM OLD.project_id) AND
         (NEW.changed_by_id IS NULL OR NEW.changed_by_id IS NOT DISTINCT FROM OLD.changed_by_id) AND
         (to_jsonb(NEW) - 'project_id' - 'changed_by_id') =
           (to_jsonb(OLD) - 'project_id' - 'changed_by_id') THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'The configuration change log is append-only' USING ERRCODE = '23514';
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER configuration_changes_append_only BEFORE UPDATE ON configuration_changes
    FOR EACH ROW EXECUTE FUNCTION ixway_configuration_changes_append_only();
    """)

    alter table(:operator_setting_changes) do
      add :plan_id, references(:mcp_plans, type: :binary_id, on_delete: :restrict)
    end

    alter table(:operator_secret_changes) do
      add :plan_id, references(:mcp_plans, type: :binary_id, on_delete: :restrict)
    end

    create index(:operator_setting_changes, [:plan_id])
    create index(:operator_secret_changes, [:plan_id])
  end

  def down do
    drop index(:operator_secret_changes, [:plan_id])
    drop index(:operator_setting_changes, [:plan_id])

    alter table(:operator_secret_changes) do
      remove :plan_id
    end

    alter table(:operator_setting_changes) do
      remove :plan_id
    end

    execute("DROP TRIGGER IF EXISTS configuration_changes_append_only ON configuration_changes")

    execute("DROP FUNCTION IF EXISTS ixway_configuration_changes_append_only()")
    drop table(:configuration_changes)
    drop table(:mcp_credential_entries)
    execute("DROP TRIGGER IF EXISTS mcp_plans_protect ON mcp_plans")
    execute("DROP FUNCTION IF EXISTS ixway_protect_mcp_plan()")
    drop table(:mcp_plans)
  end
end
