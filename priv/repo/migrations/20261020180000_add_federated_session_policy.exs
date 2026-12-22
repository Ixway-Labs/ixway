defmodule Ixway.Repo.Migrations.AddFederatedSessionPolicy do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE oidc_identity_policy (
      singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
      revision bigint NOT NULL DEFAULT 0 CHECK(revision >= 0),
      mode text NOT NULL DEFAULT 'optional' CHECK(mode IN ('optional','required')),
      connection text,
      minimum_auth_time bigint NOT NULL DEFAULT 0 CHECK(minimum_auth_time >= 0),
      CHECK(connection IS NULL OR connection ~ '^[A-Za-z0-9_.:-]{1,160}$'),
      CHECK(mode <> 'required' OR connection IS NOT NULL)
    )
    """

    execute "INSERT INTO oidc_identity_policy(singleton) VALUES(true)"

    # Keep the catalogue-wide freshness scan and its locks. Only the exact
    # untouched policy seed is fresh; changed or unknown fields must refuse.
    execute """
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
            '{"singleton":true,"revision":0,"mode":"optional","connection":null,"minimum_auth_time":0}'::jsonb)
          INTO populated FROM public.oidc_identity_policy p;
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
    """

    alter table(:oidc_login_attempts) do
      add :policy_revision, :bigint, null: false, default: 0
    end

    # Preserve live sessions under the default, permissive revision. The first
    # explicit policy update invalidates these sessions like any later update.
    execute """
    UPDATE users_tokens SET identity_evidence =
      identity_evidence || '{"identity_policy_revision":0}'::jsonb
    WHERE authenticated_method = 'oidc'
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Federated session policy cannot be discarded; use forward repair or coordinated restore."
  end
end
