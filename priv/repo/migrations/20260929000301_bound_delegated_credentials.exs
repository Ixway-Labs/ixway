defmodule Ixway.Repo.Migrations.BoundDelegatedCredentials do
  use Ecto.Migration

  def up do
    alter table(:projects) do
      add :credential_max_days, :integer, null: false, default: 30
      add :credential_rpm_limit, :integer, null: false, default: 60
      add :credential_tpm_limit, :integer, null: false, default: 100_000
      add :credential_budget_usd, :decimal
      add :credential_budget_window, :text
      add :credential_allowed_intents, {:array, :text}
    end

    create constraint(:projects, :projects_credential_policy_check,
             check:
               "credential_max_days BETWEEN 1 AND 365 AND credential_rpm_limit > 0 AND credential_tpm_limit > 0 AND ((credential_budget_usd IS NULL AND credential_budget_window IS NULL) OR (credential_budget_usd IS NOT NULL AND credential_budget_window IS NOT NULL AND credential_budget_usd > 0 AND credential_budget_window IN ('daily', 'weekly', 'monthly')))"
           )

    for name <- [:virtual_keys, :telemetry_credentials] do
      alter table(name) do
        add :expires_at, :utc_datetime
        add :issued_by_user_id, references(:users, type: :binary_id, on_delete: :restrict)
      end

      execute """
              CREATE OR REPLACE FUNCTION #{name}_immutable_authority() RETURNS trigger AS $$
              BEGIN
                IF NEW.project_id IS DISTINCT FROM OLD.project_id
                   OR NEW.owner_user_id IS DISTINCT FROM OLD.owner_user_id
                   OR NEW.custody_kind IS DISTINCT FROM OLD.custody_kind
                   OR NEW.issued_by_user_id IS DISTINCT FROM OLD.issued_by_user_id THEN
                  RAISE EXCEPTION 'credential ownership, issuer and project are immutable' USING ERRCODE = '23514';
                END IF;
                IF OLD.status = 'revoked' AND NEW.status <> 'revoked' THEN
                  RAISE EXCEPTION 'revoked credentials cannot be reactivated' USING ERRCODE = '23514';
                END IF;
                NEW.credential_version := OLD.credential_version + 1;
                RETURN NEW;
              END;
              $$ LANGUAGE plpgsql;
              """,
              """
              CREATE OR REPLACE FUNCTION #{name}_immutable_authority() RETURNS trigger AS $$
              BEGIN
                IF NEW.project_id IS DISTINCT FROM OLD.project_id
                   OR NEW.owner_user_id IS DISTINCT FROM OLD.owner_user_id
                   OR NEW.custody_kind IS DISTINCT FROM OLD.custody_kind THEN
                  RAISE EXCEPTION 'credential ownership and project are immutable' USING ERRCODE = '23514';
                END IF;
                NEW.credential_version := OLD.credential_version + 1;
                RETURN NEW;
              END;
              $$ LANGUAGE plpgsql;
              """
    end
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade credential expiry and delegated policy ceilings. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
