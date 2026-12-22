defmodule Ixway.Repo.Migrations.AddProductNews do
  use Ecto.Migration

  def up do
    Tayori.Migrations.up(version: 2)
    create index(:tayori_dismissals, [:entry_id])
    create index(:tayori_deliveries, [:step_id])

    # These two exact library-version records are shipped schema metadata.
    # Every news, read, settings and campaign row still makes a database used.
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
            '{"singleton":true,"revision":0,"mode":"optional","connection":null,"minimum_auth_time":0}'::jsonb)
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
    Tayori.Migrations.down(to: 0)
    # Shared metadata is removable only when no other mountable library or
    # backfill uses it. Never discard another library's migration custody.
    execute("""
    DO $$ BEGIN
      IF (SELECT count(*)=1 AND bool_and(library='phoenix_mountable' AND version=1
          AND install_options::jsonb='{}'::jsonb) FROM public.phoenix_mountable_schema)
         AND NOT EXISTS(SELECT FROM public.phoenix_mountable_backfills) THEN
        DROP TABLE public.phoenix_mountable_backfills;
        DROP TABLE public.phoenix_mountable_schema;
      END IF;
    END $$
    """)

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
    """)
  end
end
