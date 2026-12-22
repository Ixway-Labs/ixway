defmodule Ixway.Repo.Migrations.BindStandaloneRecoveryOwner do
  use Ecto.Migration

  def up do
    alter table(:oidc_identity_policy) do
      add :recovery_owner_id, references(:users, type: :uuid, on_delete: :restrict)
    end

    create index(:oidc_identity_policy, [:recovery_owner_id])

    create constraint(:oidc_identity_policy, :company_signin_requires_broker,
             check: "recovery_owner_id IS NULL OR mode = 'required'"
           )

    execute """
    CREATE FUNCTION ixway_protect_signin_recovery_owner() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF EXISTS (SELECT 1 FROM oidc_identity_policy WHERE recovery_owner_id = OLD.id)
        AND (NEW.role <> 'owner' OR NEW.status <> 'active' OR NEW.identity_source <> 'local'
             OR NEW.hashed_password IS NULL OR NEW.totp_secret IS NULL) THEN
        RAISE EXCEPTION 'Change company sign-in policy before retiring its recovery owner';
      END IF;
      RETURN NEW;
    END $$;
    """

    execute """
    CREATE TRIGGER users_preserve_signin_recovery BEFORE UPDATE OF
      role, status, identity_source, hashed_password, totp_secret ON users
      FOR EACH ROW EXECUTE FUNCTION ixway_protect_signin_recovery_owner()
    """

    # Managed bootstrap recognizes the entire shipped row, including the empty
    # recovery designation. Any additional field or configured policy stays held.
    execute("""
    CREATE OR REPLACE FUNCTION ixway_installation_database_fresh(project_seed jsonb) RETURNS boolean
    LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
    DECLARE item record; populated boolean; seed_matches boolean;
    BEGIN
      FOR item IN SELECT n.nspname,c.relname FROM pg_class c
        JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relkind IN ('r','p') AND NOT c.relispartition
          AND c.relname NOT IN ('schema_migrations','installation_identity','projects')
        ORDER BY c.relname
      LOOP
        EXECUTE format('LOCK TABLE %I.%I IN ACCESS EXCLUSIVE MODE', item.nspname,item.relname);
        IF item.relname='oidc_identity_policy' THEN
          SELECT count(*)<>1 OR NOT bool_and(to_jsonb(p)=
            '{"singleton":true,"revision":0,"mode":"optional","connection":null,"minimum_auth_time":0,"recovery_owner_id":null}'::jsonb)
          INTO populated FROM public.oidc_identity_policy p;
        ELSIF item.relname='phoenix_mountable_schema' THEN
          SELECT count(*)<>2 OR NOT bool_and(
            ((library='phoenix_mountable' AND version=1) OR (library='tayori' AND version=2))
            AND install_options::jsonb='{}'::jsonb)
          INTO populated FROM public.phoenix_mountable_schema;
        ELSE
          EXECUTE format('SELECT EXISTS(SELECT FROM %I.%I)', item.nspname,item.relname) INTO populated;
        END IF;
        IF populated THEN RETURN false; END IF;
      END LOOP;
      LOCK TABLE public.projects IN ACCESS EXCLUSIVE MODE;
      SELECT count(*)=1 AND bool_and(
        (to_jsonb(p)-ARRAY['inserted_at','updated_at'])=project_seed AND inserted_at=updated_at)
        INTO seed_matches FROM public.projects p;
      RETURN seed_matches;
    END $$
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "Downgrading would reopen locally authenticated sessions. Use forward repair."
  end
end
