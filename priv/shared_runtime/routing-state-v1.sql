-- Install under migration authority in the same transaction as the revoke.
-- Apply on a closed candidate database with legacy application logins fenced.
CREATE FUNCTION ixway_scope.convert_routing_state(
  source_installation uuid, destination_tenant uuid, writer name, reader name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  LOCK TABLE public.installation_identity IN SHARE MODE;
  LOCK TABLE ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.routing_control_state, public.routing_tariff_imports IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments) THEN
    RAISE EXCEPTION 'routing storage requires an explicit source mapping before assignments'
      USING ERRCODE = '22023';
  END IF;

  IF (SELECT count(*) FROM pg_roles r
      WHERE r.rolname IN (writer, reader) AND r.rolcanlogin
        AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
        AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member = r.oid)
        AND NOT EXISTS (
          SELECT FROM pg_database WHERE datname = current_database() AND datdba = r.oid
        )
        AND NOT EXISTS (
          SELECT FROM pg_class c
          WHERE c.oid IN ('public.routing_control_state'::regclass, 'public.routing_tariff_imports'::regclass)
            AND c.relowner = r.oid
        )
     ) <> 2 THEN
    RAISE EXCEPTION 'routing storage requires separate restricted writer and reader logins'
      USING ERRCODE = '22023';
  END IF;

  -- Refuse unexpected grants before applying the slice's explicit access matrix.
  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
    WHERE c.oid IN ('public.routing_control_state'::regclass, 'public.routing_tariff_imports'::regclass)
      AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
    WHERE a.attrelid IN ('public.routing_control_state'::regclass, 'public.routing_tariff_imports'::regclass)
  ) THEN
    RAISE EXCEPTION 'routing storage has existing grants to reconcile'
      USING ERRCODE = '22023';
  END IF;

  ALTER TABLE public.routing_control_state ADD COLUMN tenant_id uuid;
  ALTER TABLE public.routing_tariff_imports ADD COLUMN tenant_id uuid;

  UPDATE public.routing_control_state SET tenant_id = destination_tenant;
  UPDATE public.routing_tariff_imports SET tenant_id = destination_tenant;

  ALTER TABLE public.routing_control_state
    ALTER COLUMN tenant_id SET NOT NULL,
    ALTER COLUMN tenant_id SET DEFAULT ixway_scope.current_tenant(),
    DROP CONSTRAINT routing_control_state_pkey,
    ADD PRIMARY KEY (tenant_id, id);
  ALTER TABLE public.routing_tariff_imports
    ALTER COLUMN tenant_id SET NOT NULL,
    ALTER COLUMN tenant_id SET DEFAULT ixway_scope.current_tenant(),
    DROP CONSTRAINT routing_tariff_imports_pkey,
    ADD PRIMARY KEY (tenant_id, id);

  DROP INDEX public.routing_tariff_imports_source_inserted_at_index;
  CREATE INDEX routing_tariff_imports_tenant_source_inserted_at_index
    ON public.routing_tariff_imports (tenant_id, source, inserted_at);

  CREATE POLICY tenant_rows ON public.routing_control_state
    USING (tenant_id = (SELECT ixway_scope.current_tenant()))
    WITH CHECK (tenant_id = (SELECT ixway_scope.current_tenant()));
  CREATE POLICY tenant_rows ON public.routing_tariff_imports
    USING (tenant_id = (SELECT ixway_scope.current_tenant()))
    WITH CHECK (tenant_id = (SELECT ixway_scope.current_tenant()));

  ALTER TABLE public.routing_control_state ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.routing_control_state FORCE ROW LEVEL SECURITY;
  ALTER TABLE public.routing_tariff_imports ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.routing_tariff_imports FORCE ROW LEVEL SECURITY;

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I, %I', writer, reader);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
      ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
      ixway_scope.current_tenant() TO %I, %I', writer, reader);
  EXECUTE format(
    'GRANT SELECT ON public.routing_control_state, public.routing_tariff_imports TO %I, %I',
    writer, reader
  );
  EXECUTE format('GRANT INSERT (id, document, inserted_at, updated_at), UPDATE (document, updated_at)
    ON public.routing_control_state TO %I', writer);
  EXECUTE format('GRANT INSERT (id, source, digest, document, inserted_at)
    ON public.routing_tariff_imports TO %I', writer);
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_routing_state(uuid, uuid, name, name) FROM PUBLIC;
