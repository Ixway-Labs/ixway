defmodule Ixway.Repo.Migrations.HardenPlatformApiKeyState do
  use Ecto.Migration

  def up do
    create constraint(:automation_identities, :automation_status_valid,
             check: "status IN ('active', 'revoked')"
           )

    create constraint(:automation_identities, :automation_revision_positive,
             check: "revision > 0"
           )

    create constraint(:automation_identities, :automation_token_hash_valid,
             check: "octet_length(token_hash) = 32"
           )

    create constraint(:automation_identities, :automation_expiry_finite,
             check: "isfinite(expires_at)"
           )

    execute("""
    CREATE OR REPLACE FUNCTION ixway_protect_platform_key_custody() RETURNS trigger AS $$
    BEGIN
      IF NEW.custody_kind IS DISTINCT FROM OLD.custody_kind OR
         NEW.custodian_user_id IS DISTINCT FROM OLD.custodian_user_id THEN
        RAISE EXCEPTION 'Platform key custody is immutable; revoke and issue a replacement'
          USING ERRCODE = '23514';
      END IF;
      IF OLD.status = 'revoked' AND NEW.status IS DISTINCT FROM 'revoked' THEN
        RAISE EXCEPTION 'A revoked platform key cannot be reactivated' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$ LANGUAGE plpgsql;
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade platform key state protection. Use forward repair or restore a premigration database."
  end
end
