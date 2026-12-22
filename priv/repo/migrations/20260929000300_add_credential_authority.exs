defmodule Ixway.Repo.Migrations.AddCredentialAuthority do
  use Ecto.Migration

  def up do
    for name <- [:virtual_keys, :telemetry_credentials] do
      alter table(name) do
        add :owner_user_id, references(:users, type: :binary_id, on_delete: :restrict)
        add :service_custodian_user_id, references(:users, type: :binary_id, on_delete: :restrict)
        add :custody_kind, :text, null: false, default: "legacy"
        add :credential_version, :bigint, null: false, default: 1
      end

      create index(name, [:owner_user_id])
      create index(name, [:service_custodian_user_id])

      create constraint(name, "#{name}_custody_check",
               check:
                 "(custody_kind = 'personal' AND owner_user_id IS NOT NULL AND service_custodian_user_id IS NULL) OR " <>
                   "(custody_kind = 'service' AND owner_user_id IS NULL AND service_custodian_user_id IS NOT NULL) OR " <>
                   "(custody_kind IN ('legacy', 'system') AND owner_user_id IS NULL AND service_custodian_user_id IS NULL)"
             )

      execute """
      CREATE FUNCTION #{name}_immutable_authority() RETURNS trigger AS $$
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

      execute """
      CREATE TRIGGER #{name}_immutable_authority
      BEFORE UPDATE ON #{name}
      FOR EACH ROW EXECUTE FUNCTION #{name}_immutable_authority();
      """
    end
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade immutable credential custody and authority. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
