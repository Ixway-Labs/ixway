defmodule Ixway.Repo.Migrations.AddPlatformApiKeyCustody do
  use Ecto.Migration

  def up do
    alter table(:automation_identities) do
      add :custody_kind, :text, null: false, default: "deployment"
      add :custodian_user_id, references(:users, type: :binary_id, on_delete: :restrict)
      add :rotated_at, :utc_datetime
    end

    create index(:automation_identities, [:custodian_user_id])

    create constraint(:automation_identities, :automation_custody_consistent,
             check:
               "(custody_kind = 'human' AND custodian_user_id IS NOT NULL) OR " <>
                 "(custody_kind = 'deployment' AND custodian_user_id IS NULL)"
           )

    execute("""
    CREATE FUNCTION ixway_protect_platform_key_custody() RETURNS trigger AS $$
    BEGIN
      IF NEW.custody_kind IS DISTINCT FROM OLD.custody_kind OR
         NEW.custodian_user_id IS DISTINCT FROM OLD.custodian_user_id THEN
        RAISE EXCEPTION 'Platform key custody is immutable; revoke and issue a replacement';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER protect_platform_key_custody
    BEFORE UPDATE ON automation_identities
    FOR EACH ROW EXECUTE FUNCTION ixway_protect_platform_key_custody();
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade platform key custody. Use forward repair or restore a premigration database."
  end
end
