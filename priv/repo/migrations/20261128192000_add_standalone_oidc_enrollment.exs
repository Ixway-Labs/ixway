defmodule Ixway.Repo.Migrations.AddStandaloneOidcEnrollment do
  use Ecto.Migration

  def up do
    alter table(:oidc_login_attempts) do
      add :enrollment_session_id, references(:users_tokens, type: :uuid, on_delete: :delete_all)
      add :verified_subject, :text
      add :verified_issuer, :text
      add :verified_client, :text
      add :verified_acr, :text
    end

    create index(:oidc_login_attempts, [:enrollment_session_id])

    # The original guard remains unconditional on managed installations.
    # Standalone conversion requires the new binding and credential retirement
    # in the same transaction. A revoked binding remains a permanent tombstone.
    execute """
    CREATE OR REPLACE FUNCTION ixway_guard_identity_source() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.identity_source IS DISTINCT FROM OLD.identity_source AND NOT (
        OLD.identity_source = 'local' AND NEW.identity_source = 'external'
        AND EXISTS (SELECT 1 FROM installation_identity WHERE singleton AND mode='standalone')
        AND EXISTS (SELECT 1 FROM external_identities WHERE user_id=NEW.id AND status='active'
                    AND directory_id='standalone:' || NEW.id::text)
      ) THEN
        RAISE EXCEPTION 'account identity source is immutable';
      END IF;
      IF NEW.identity_source = 'external' AND NEW.status = 'active' AND EXISTS
        (SELECT 1 FROM external_identities WHERE user_id=NEW.id AND status='revoked') THEN
        RAISE EXCEPTION 'revoked external identity cannot be reactivated';
      END IF;
      RETURN NEW;
    END $$;
    """
  end

  def down do
    raise Ecto.MigrationError,
          "A standalone identity transition cannot restore retired credentials. Use forward repair."
  end
end
