-- Install under migration authority in the same transaction as the revoke.
-- Apply on a closed candidate database with legacy application logins fenced.
CREATE FUNCTION ixway_scope.convert_pricing(
  source_installation uuid, destination_tenant uuid, writer name, reader name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.price_rows IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments) THEN
    RAISE EXCEPTION 'pricing conversion requires an explicit source mapping before assignments'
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
          WHERE c.oid IN ('public.price_rows'::regclass, 'public.ixq_prices'::regclass)
            AND c.relowner = r.oid
        )
     ) <> 2 THEN
    RAISE EXCEPTION 'pricing conversion requires separate restricted writer and reader logins'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
    WHERE c.oid IN ('public.price_rows'::regclass, 'public.ixq_prices'::regclass)
      AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
    WHERE a.attrelid IN ('public.price_rows'::regclass, 'public.ixq_prices'::regclass)
  ) THEN
    RAISE EXCEPTION 'pricing storage has existing grants to reconcile' USING ERRCODE = '22023';
  END IF;

  ALTER TABLE public.price_rows ADD COLUMN tenant_id uuid;
  UPDATE public.price_rows SET tenant_id = destination_tenant;

  ALTER TABLE public.price_rows
    ALTER COLUMN tenant_id SET NOT NULL,
    ALTER COLUMN tenant_id SET DEFAULT ixway_scope.current_tenant(),
    DROP CONSTRAINT price_rows_pkey,
    ADD PRIMARY KEY (tenant_id, id);

  DROP INDEX public.price_rows_pattern_usage_type_index;
  CREATE INDEX price_rows_tenant_pattern_usage_type_index
    ON public.price_rows (tenant_id, pattern, usage_type);

  CREATE POLICY tenant_rows ON public.price_rows
    USING (tenant_id = (SELECT ixway_scope.current_tenant()))
    WITH CHECK (tenant_id = (SELECT ixway_scope.current_tenant()));
  ALTER TABLE public.price_rows ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.price_rows FORCE ROW LEVEL SECURITY;
  ALTER VIEW public.ixq_prices SET (security_invoker = true);

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I, %I', writer, reader);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
      ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
      ixway_scope.current_tenant() TO %I, %I', writer, reader);
  EXECUTE format('GRANT SELECT ON public.price_rows, public.ixq_prices TO %I, %I', writer, reader);
  EXECUTE format('GRANT INSERT (id, pattern, usage_type, usd_per_million, effective_from,
    effective_to, provenance, source_ref, backend_id, inserted_at, updated_at),
    UPDATE (effective_to, updated_at) ON public.price_rows TO %I', writer);
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_pricing(uuid, uuid, name, name) FROM PUBLIC;
