-- Install as migration authority, then apply on a closed candidate with legacy logins fenced.
CREATE FUNCTION ixway_scope.convert_query_policy(
  source_installation uuid, destination_tenant uuid, reader name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  relations regclass[] := ARRAY[
    'public.operator_settings'::regclass, 'public.operator_setting_revisions'::regclass
  ];
  relation regclass;
  policy_keys text[] := ARRAY[
    'query.enabled', 'query.prose_visible', 'query.max_window_days', 'query.row_cap',
    'insights.individual_level', 'insights.min_group_size',
    'insights.individual_narratives', 'ask.include_content'
  ];
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.operator_settings, public.operator_setting_revisions IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments) THEN
    RAISE EXCEPTION 'query policy requires an explicit source mapping before assignments'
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
    RAISE EXCEPTION 'query policy requires a restricted reader login' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
     WHERE c.oid = ANY(relations) AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
     WHERE a.attrelid = ANY(relations)
  ) OR EXISTS (SELECT FROM pg_policy WHERE polrelid = ANY(relations)) THEN
    RAISE EXCEPTION 'query policy relations have existing privileges or policies to reconcile'
      USING ERRCODE = '22023';
  END IF;

  -- Keep the source's actor references without permitting references from
  -- sibling tenants to the installation's still-unconverted user table.
  EXECUTE format('ALTER TABLE public.operator_settings ADD COLUMN tenant_id uuid,
    ADD CONSTRAINT operator_settings_legacy_actor_tenant
      CHECK (updated_by_id IS NULL OR tenant_id = %L::uuid)', destination_tenant);
  ALTER TABLE public.operator_setting_revisions ADD COLUMN tenant_id uuid;
  UPDATE public.operator_settings SET tenant_id = destination_tenant;
  UPDATE public.operator_setting_revisions SET tenant_id = destination_tenant;

  ALTER TABLE public.operator_settings ALTER COLUMN tenant_id SET NOT NULL,
    DROP CONSTRAINT operator_settings_pkey, ADD PRIMARY KEY (tenant_id, key);
  ALTER TABLE public.operator_setting_revisions ALTER COLUMN tenant_id SET NOT NULL,
    DROP CONSTRAINT operator_setting_revisions_pkey, ADD PRIMARY KEY (tenant_id, key),
    ADD CONSTRAINT operator_setting_revisions_positive CHECK (revision > 0);

  FOREACH relation IN ARRAY relations LOOP
    EXECUTE format('CREATE POLICY query_policy_read ON %s FOR SELECT TO %I
      USING (tenant_id = (SELECT ixway_scope.current_tenant()) AND key = ANY(%L::text[]))',
      relation, reader, policy_keys);
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY', relation);
    EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', relation);
  END LOOP;

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I', reader);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
    ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
    ixway_scope.current_tenant() TO %I', reader);
  EXECUTE format('GRANT SELECT (tenant_id, key, value) ON public.operator_settings TO %I', reader);
  EXECUTE format('GRANT SELECT (tenant_id, key, revision) ON public.operator_setting_revisions TO %I',
    reader);
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_query_policy(uuid, uuid, name) FROM PUBLIC;
