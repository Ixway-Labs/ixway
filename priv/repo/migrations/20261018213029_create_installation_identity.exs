defmodule Ixway.Repo.Migrations.CreateInstallationIdentity do
  use Ecto.Migration

  def up do
    create table(:installation_identity, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :singleton, :boolean, null: false, default: true
      add :mode, :text, null: false
      add :authority_epoch, :bigint, null: false, default: 0
      add :placement_generation, :bigint, null: false, default: 1
      add :trust, :map
      add :bootstrap_hash, :binary
      add :bootstrap_expires_at, :utc_datetime_usec
      add :bound_at, :utc_datetime_usec
    end

    create unique_index(:installation_identity, [:singleton])

    create constraint(:installation_identity, :installation_singleton,
             check:
               "singleton AND mode IN ('standalone','managed') AND authority_epoch>=0 AND placement_generation>0"
           )

    create constraint(:installation_identity, :installation_bootstrap,
             check:
               "(mode='standalone' AND bootstrap_hash IS NULL AND trust IS NULL) OR (mode='managed' AND octet_length(bootstrap_hash)=32 AND bootstrap_expires_at IS NOT NULL)"
           )

    execute("""
    CREATE FUNCTION ixway_installation_binding_guard() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.id<>OLD.id OR NEW.mode<>OLD.mode OR NEW.authority_epoch<OLD.authority_epoch
        OR NEW.placement_generation<OLD.placement_generation THEN
        RAISE EXCEPTION 'installation binding is immutable' USING ERRCODE='23514';
      END IF;
      RETURN NEW;
    END $$
    """)

    execute(
      "CREATE TRIGGER installation_binding_guard BEFORE UPDATE ON installation_identity FOR EACH ROW EXECUTE FUNCTION ixway_installation_binding_guard()"
    )

    create table(:management_receipts, primary_key: false) do
      add :installation_id, references(:installation_identity, type: :uuid, on_delete: :restrict),
        null: false

      add :caller, :text, null: false
      add :epoch, :bigint, null: false
      add :kind, :text, null: false
      add :operation_id, :uuid, null: false
      add :request_hash, :binary, null: false
      add :result, :map, null: false

      timestamps(
        type: :utc_datetime_usec,
        updated_at: false,
        default: fragment("timezone('utc', now())")
      )
    end

    create unique_index(
             :management_receipts,
             [:installation_id, :caller, :epoch, :kind, :operation_id],
             name: :management_receipt_identity
           )

    create constraint(:management_receipts, :management_receipt_hash,
             check: "octet_length(request_hash)=32"
           )

    create index(:management_receipts, [:installation_id, :operation_id])

    # Invoker rights, not SECURITY DEFINER. Initialization runs under deployment
    # custody. Catalog-owned identifiers are quoted and the locks prevent writes
    # racing the empty-database check. Exclude only metadata and the sole seed.
    execute("""
    CREATE FUNCTION ixway_installation_database_fresh(project_seed jsonb) RETURNS boolean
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
        EXECUTE format('SELECT EXISTS(SELECT FROM %I.%I)', item.nspname,item.relname) INTO populated;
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
    raise "installation identity and management receipts must survive rollback; restore a verified pre-upgrade database instead"
  end
end
