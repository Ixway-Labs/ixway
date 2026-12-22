-- Install as migration authority, then convert an offline copy with legacy writers fenced.
CREATE FUNCTION ixway_scope.convert_usage_receipts(
  source_installation uuid, destination_tenant uuid, reader name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.usage_receipts IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments) THEN
    RAISE EXCEPTION 'receipt storage requires an explicit source mapping before assignments'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT FROM pg_roles r
     WHERE r.rolname = reader AND r.rolcanlogin
       AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
       AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member = r.oid)
       AND NOT EXISTS (
         SELECT FROM pg_database WHERE datname = current_database() AND datdba = r.oid
       )
       AND NOT EXISTS (
         SELECT FROM pg_class c WHERE c.oid = 'public.usage_receipts'::regclass AND c.relowner = r.oid
       )
  ) THEN
    RAISE EXCEPTION 'receipt storage requires a restricted reader login' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
     WHERE c.oid = 'public.usage_receipts'::regclass AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
     WHERE a.attrelid = 'public.usage_receipts'::regclass
  ) OR EXISTS (SELECT FROM pg_policy WHERE polrelid = 'public.usage_receipts'::regclass) THEN
    RAISE EXCEPTION 'receipt storage has existing privileges or policies to reconcile'
      USING ERRCODE = '22023';
  END IF;

  EXECUTE format('ALTER TABLE public.usage_receipts ADD COLUMN tenant_id uuid NOT NULL DEFAULT %L::uuid',
    destination_tenant);
  ALTER TABLE public.usage_receipts ALTER COLUMN tenant_id DROP DEFAULT,
    ADD CONSTRAINT usage_receipts_payload_id_matches
      CHECK (payload->>'id' IS NOT DISTINCT FROM id::text);

  CREATE INDEX usage_receipts_tenant_pending_index
    ON public.usage_receipts (tenant_id, inserted_at, id) WHERE acknowledged_at IS NULL;

  -- Keep the standalone payload/digest protection and make ownership immutable too.
  CREATE TRIGGER tenant_receipt_owner_immutable BEFORE UPDATE ON public.usage_receipts
    FOR EACH ROW WHEN (OLD.tenant_id IS DISTINCT FROM NEW.tenant_id)
    EXECUTE FUNCTION ixway_scope.reject_receipt_owner_change();

  EXECUTE format('CREATE POLICY tenant_pending_receipts ON public.usage_receipts FOR SELECT TO %I
    USING (tenant_id = (SELECT ixway_scope.current_tenant()) AND acknowledged_at IS NULL)', reader);
  ALTER TABLE public.usage_receipts ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.usage_receipts FORCE ROW LEVEL SECURITY;

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I', reader);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
    ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
    ixway_scope.current_tenant() TO %I', reader);
  EXECUTE format('GRANT SELECT (tenant_id, id, payload, digest, inserted_at, acknowledged_at)
    ON public.usage_receipts TO %I', reader);
END
$$;
-- statement
CREATE FUNCTION ixway_scope.reject_receipt_owner_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'receipt ownership is immutable' USING ERRCODE = '23514';
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.reject_receipt_owner_change() FROM PUBLIC;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_usage_receipts(uuid, uuid, name) FROM PUBLIC;
