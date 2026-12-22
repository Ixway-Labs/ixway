defmodule Ixway.Repo.Migrations.RequireCompleteCredentialBudgetPolicy do
  use Ecto.Migration

  def up do
    drop constraint(:projects, :projects_credential_policy_check)

    create constraint(:projects, :projects_credential_policy_check,
             check:
               "credential_max_days BETWEEN 1 AND 365 AND credential_rpm_limit > 0 AND credential_tpm_limit > 0 AND ((credential_budget_usd IS NULL AND credential_budget_window IS NULL) OR (credential_budget_usd IS NOT NULL AND credential_budget_window IS NOT NULL AND credential_budget_usd > 0 AND credential_budget_window IN ('daily', 'weekly', 'monthly')))"
           )
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade complete credential budget constraints. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
