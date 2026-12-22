defmodule Ixway.Repo.Migrations.BindExternalIdentities do
  use Ecto.Migration

  def up do
    alter table(:users) do
      add :identity_source, :text, null: false, default: "local"
    end

    create constraint(:users, :users_identity_source,
             check: "identity_source IN ('local','external')"
           )

    create constraint(:users, :users_external_credentials,
             check:
               "identity_source = 'local' OR (hashed_password IS NULL AND totp_secret IS NULL AND totp_last_step IS NULL)"
           )

    create table(:external_identities, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :directory_id, :text, null: false
      add :issuer, :text, null: false
      add :subject, :text, null: false
      add :client_id, :text, null: false
      add :user_id, references(:users, type: :uuid, on_delete: :restrict), null: false
      add :revision, :bigint, null: false, default: 1
      add :status, :text, null: false, default: "active"
      timestamps(type: :utc_datetime)
    end

    create unique_index(:external_identities, [:directory_id])
    create unique_index(:external_identities, [:issuer, :subject, :client_id])
    create unique_index(:external_identities, [:user_id])

    create constraint(:external_identities, :external_identity_state,
             check: "revision > 0 AND status IN ('active','revoked')"
           )

    # Bindings are permanent tombstones. Rejoin and owner recovery require an
    # explicit future reconciliation contract, never an email match or upsert.
    execute """
    CREATE FUNCTION ixway_guard_external_identity() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'external identity tombstones cannot be deleted';
      END IF;
      IF ROW(NEW.id,NEW.directory_id,NEW.issuer,NEW.subject,NEW.client_id,NEW.user_id)
          IS DISTINCT FROM ROW(OLD.id,OLD.directory_id,OLD.issuer,OLD.subject,OLD.client_id,OLD.user_id)
         OR NEW.revision <= OLD.revision OR OLD.status = 'revoked' THEN
        RAISE EXCEPTION 'external identity binding is immutable';
      END IF;
      RETURN NEW;
    END $$;
    """

    execute """
    CREATE TRIGGER external_identity_guard BEFORE UPDATE OR DELETE ON external_identities
      FOR EACH ROW EXECUTE FUNCTION ixway_guard_external_identity();
    """

    execute """
    CREATE FUNCTION ixway_guard_identity_source() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.identity_source IS DISTINCT FROM OLD.identity_source THEN
        RAISE EXCEPTION 'account identity source is immutable';
      END IF;
      IF NEW.identity_source = 'external' AND NEW.status = 'active' AND EXISTS
        (SELECT 1 FROM external_identities WHERE user_id=NEW.id AND status='revoked') THEN
        RAISE EXCEPTION 'revoked external identity cannot be reactivated';
      END IF;
      RETURN NEW;
    END $$;
    """

    execute """
    CREATE TRIGGER user_identity_source_guard BEFORE UPDATE ON users
      FOR EACH ROW EXECUTE FUNCTION ixway_guard_identity_source();
    """

    alter table(:users_tokens) do
      add :external_identity_id,
          references(:external_identities, type: :uuid, on_delete: :restrict)

      add :external_identity_revision, :bigint
      add :identity_evidence, :map
      add :expires_at, :utc_datetime
    end

    create index(:users_tokens, [:external_identity_id])

    drop constraint(:users_tokens, :users_tokens_authentication_method)

    create constraint(:users_tokens, :users_tokens_authentication_method,
             check: "authenticated_method IN ('legacy','magic_link','password','oidc')"
           )

    create constraint(:users_tokens, :users_tokens_oidc_evidence,
             check:
               "authenticated_method <> 'oidc' OR (external_identity_id IS NOT NULL AND external_identity_revision > 0 AND identity_evidence IS NOT NULL AND expires_at IS NOT NULL AND authenticated_at IS NOT NULL)"
           )

    create table(:oidc_login_attempts, primary_key: false) do
      add :token_hash, :binary, primary_key: true
      add :provider, :text, null: false
      add :expires_at, :utc_datetime, null: false
      add :consumed_at, :utc_datetime
      add :finished_at, :utc_datetime
    end

    create index(:oidc_login_attempts, [:expires_at])
  end

  def down do
    raise Ecto.MigrationError,
          "External identity custody cannot be downgraded. Use forward repair or restore the database and deployment together."
  end
end
