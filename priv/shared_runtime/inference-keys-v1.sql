-- Install as migration authority, then convert an offline copy with legacy writers fenced.
CREATE FUNCTION ixway_scope.convert_inference_keys(
  source_installation uuid, destination_tenant uuid, reader name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  relations regclass[] := ARRAY['public.projects'::regclass, 'public.virtual_keys'::regclass];
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.projects, public.virtual_keys IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments) THEN
    RAISE EXCEPTION 'inference key storage requires an explicit source mapping before assignments'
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
       AND NOT EXISTS (SELECT FROM pg_class c WHERE c.oid = ANY(relations) AND c.relowner = r.oid)
  ) THEN
    RAISE EXCEPTION 'inference key storage requires a restricted reader login' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
     WHERE c.oid = ANY(relations) AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
     WHERE a.attrelid = ANY(relations)
  ) OR EXISTS (SELECT FROM pg_policy WHERE polrelid = ANY(relations)) THEN
    RAISE EXCEPTION 'inference key relations have existing privileges or policies to reconcile'
      USING ERRCODE = '22023';
  END IF;

  -- A constant column default maps existing rows without firing the
  -- project and credential version triggers. Future inserts specify a tenant.
  EXECUTE format('ALTER TABLE public.projects ADD COLUMN tenant_id uuid NOT NULL DEFAULT %L::uuid',
    destination_tenant);
  EXECUTE format('ALTER TABLE public.virtual_keys ADD COLUMN tenant_id uuid NOT NULL DEFAULT %L::uuid',
    destination_tenant);

  -- Other relations still reference these globally unique IDs.
  ALTER TABLE public.projects ALTER COLUMN tenant_id DROP DEFAULT,
    ADD CONSTRAINT projects_tenant_id_key UNIQUE (tenant_id, id);
  ALTER TABLE public.virtual_keys ALTER COLUMN tenant_id DROP DEFAULT,
    ADD CONSTRAINT virtual_keys_tenant_project_fkey FOREIGN KEY (tenant_id, project_id)
      REFERENCES public.projects(tenant_id, id) ON DELETE RESTRICT;

  -- Users and applications still belong to the source installation.
  EXECUTE format('ALTER TABLE public.virtual_keys ADD CONSTRAINT virtual_keys_legacy_actor_tenant
    CHECK (tenant_id = %L::uuid OR (owner_user_id IS NULL AND service_custodian_user_id IS NULL
      AND issued_by_user_id IS NULL AND application_id IS NULL))', destination_tenant);

  DROP INDEX public.projects_slug_index;
  DROP INDEX public.virtual_keys_name_index;
  DROP INDEX public.virtual_keys_key_hash_index;
  CREATE UNIQUE INDEX projects_tenant_slug_index ON public.projects (tenant_id, slug);
  CREATE UNIQUE INDEX virtual_keys_tenant_name_index ON public.virtual_keys (tenant_id, name);
  CREATE UNIQUE INDEX virtual_keys_tenant_key_hash_index ON public.virtual_keys (tenant_id, key_hash);
  CREATE INDEX virtual_keys_tenant_project_index ON public.virtual_keys (tenant_id, project_id);

  EXECUTE format('CREATE POLICY tenant_admission_read ON public.projects FOR SELECT TO %I
    USING (tenant_id = (SELECT ixway_scope.current_tenant()))', reader);
  EXECUTE format('CREATE POLICY tenant_admission_read ON public.virtual_keys FOR SELECT TO %I
    USING (tenant_id = (SELECT ixway_scope.current_tenant())
      AND custody_kind = ''legacy'' AND role IS NULL)', reader);

  ALTER TABLE public.projects ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.projects FORCE ROW LEVEL SECURITY;
  ALTER TABLE public.virtual_keys ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.virtual_keys FORCE ROW LEVEL SECURITY;

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I', reader);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
    ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
    ixway_scope.current_tenant() TO %I', reader);
  EXECUTE format('GRANT SELECT (tenant_id, id, status) ON public.projects TO %I', reader);
  EXECUTE format('GRANT SELECT (tenant_id, id, project_id, key_hash, status, expires_at,
    credential_version) ON public.virtual_keys TO %I', reader);
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_inference_keys(uuid, uuid, name) FROM PUBLIC;
