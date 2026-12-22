defmodule Ixway.Repo.Migrations.OpenStockDefaultProjectEnvelope do
  use Ecto.Migration

  @default "00000000-0000-0000-0000-000000000001"

  def up do
    execute """
    ALTER TABLE projects
      ALTER COLUMN credential_max_days DROP NOT NULL,
      ALTER COLUMN credential_rpm_limit DROP NOT NULL,
      ALTER COLUMN credential_tpm_limit DROP NOT NULL,
      ADD CONSTRAINT projects_named_credential_ceilings CHECK (
        id = '#{@default}' OR (credential_max_days IS NOT NULL AND
          credential_rpm_limit IS NOT NULL AND credential_tpm_limit IS NOT NULL))
    """

    # Revision one is the untouched seed. An operator may have deliberately
    # returned a customized project to the original numbers.
    execute """
    UPDATE projects SET credential_max_days = NULL, credential_rpm_limit = NULL,
      credential_tpm_limit = NULL, profile_mode = 'build'
    WHERE id = '#{@default}' AND revision = 1 AND profile_mode = 'pick'
      AND credential_max_days = 30 AND credential_rpm_limit = 60 AND credential_tpm_limit = 100000
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Restore the previous project policy from backup before downgrading."
  end
end
