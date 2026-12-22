-- Install and call on the closed candidate after converting projects, keys and settlement.
-- New tenants are explicitly provisioned. Serving logins cannot select or change these records.
CREATE TABLE ixway_scope.inference_organizations (
  tenant_id uuid PRIMARY KEY, source_installation uuid NOT NULL UNIQUE,
  mode text NOT NULL CHECK (mode IN ('standalone','managed'))
);
-- statement
ALTER TABLE ixway_scope.inference_organizations ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_organizations FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_organization_owner ON ixway_scope.inference_organizations TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE FUNCTION ixway_scope.convert_inference_identities(source uuid, tenant uuid) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp SET row_security=off AS $$
DECLARE
  tables regclass[] := ARRAY['public.users'::regclass,'public.account_access_grants'::regclass,'public.applications'::regclass,
    'public.external_identities'::regclass,'public.managed_authority_principals'::regclass,'public.managed_owner_grants'::regclass];
  relation regclass;
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.users, public.account_access_grants, public.applications, public.external_identities,
    public.managed_authority_principals, public.managed_owner_grants, public.projects, public.virtual_keys IN ACCESS EXCLUSIVE MODE;
  IF source IS NULL OR tenant IS NULL OR EXISTS(SELECT FROM ixway_scope.assignments)
    OR NOT EXISTS(SELECT FROM public.installation_identity WHERE singleton AND id=source)
    OR EXISTS(SELECT FROM public.projects WHERE tenant_id <> tenant)
    OR EXISTS(SELECT FROM public.virtual_keys WHERE tenant_id <> tenant)
    OR EXISTS(SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) a WHERE c.oid=ANY(tables) AND c.relowner<>a.grantee)
    OR EXISTS(SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl) acl WHERE a.attrelid=ANY(tables))
    OR EXISTS(SELECT FROM pg_policy WHERE polrelid=ANY(tables)) THEN
    RAISE EXCEPTION 'credential identities require a closed, reconciled source tenant' USING ERRCODE='23514';
  END IF;
  INSERT INTO ixway_scope.inference_organizations SELECT tenant,id,mode FROM public.installation_identity WHERE singleton AND id=source;

  FOREACH relation IN ARRAY tables LOOP
    EXECUTE format('ALTER TABLE %s ADD COLUMN tenant_id uuid NOT NULL DEFAULT %L::uuid',relation,tenant);
    EXECUTE format('ALTER TABLE %s ALTER COLUMN tenant_id DROP DEFAULT',relation);
    EXECUTE format('ALTER TABLE %s ADD FOREIGN KEY (tenant_id) REFERENCES ixway_scope.inference_organizations(tenant_id)',relation);
    EXECUTE format('ALTER TABLE %s ENABLE ROW LEVEL SECURITY',relation);
    EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY',relation);
    EXECUTE format('CREATE POLICY inference_identity_owner ON %s FOR SELECT TO CURRENT_USER USING (tenant_id=(SELECT ixway_scope.current_tenant()))',relation);
  END LOOP;

  ALTER TABLE public.users ADD UNIQUE(tenant_id,id);
  DROP INDEX public.users_email_index;
  CREATE UNIQUE INDEX users_tenant_email ON public.users(tenant_id,email);
  ALTER TABLE public.account_access_grants
    ADD FOREIGN KEY(tenant_id,user_id) REFERENCES public.users(tenant_id,id),
    ADD FOREIGN KEY(tenant_id,project_id) REFERENCES public.projects(tenant_id,id);
  ALTER TABLE public.applications ADD UNIQUE(tenant_id,project_id,id),
    ADD FOREIGN KEY(tenant_id,project_id) REFERENCES public.projects(tenant_id,id);
  ALTER TABLE public.external_identities ADD UNIQUE(tenant_id,id,user_id),
    ADD FOREIGN KEY(tenant_id,user_id) REFERENCES public.users(tenant_id,id);
  ALTER TABLE public.managed_owner_grants DROP CONSTRAINT managed_owner_grants_directory_id_fkey;
  DROP INDEX public.external_identities_directory_id_index;
  DROP INDEX public.external_identities_issuer_subject_client_id_index;
  CREATE UNIQUE INDEX external_identities_tenant_directory ON public.external_identities(tenant_id,directory_id);
  CREATE UNIQUE INDEX external_identities_tenant_subject ON public.external_identities(tenant_id,issuer,subject,client_id);
  ALTER TABLE public.managed_owner_grants ADD FOREIGN KEY(tenant_id,directory_id)
    REFERENCES public.external_identities(tenant_id,directory_id) ON DELETE RESTRICT;
  ALTER TABLE public.managed_authority_principals ADD FOREIGN KEY(tenant_id,binding_id,user_id)
    REFERENCES public.external_identities(tenant_id,id,user_id);
  ALTER TABLE public.virtual_keys
    ADD FOREIGN KEY(tenant_id,owner_user_id) REFERENCES public.users(tenant_id,id),
    ADD FOREIGN KEY(tenant_id,service_custodian_user_id) REFERENCES public.users(tenant_id,id),
    ADD FOREIGN KEY(tenant_id,issued_by_user_id) REFERENCES public.users(tenant_id,id),
    ADD FOREIGN KEY(tenant_id,project_id,application_id) REFERENCES public.applications(tenant_id,project_id,id),
    DROP CONSTRAINT virtual_keys_legacy_actor_tenant;
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.convert_inference_identities(uuid,uuid) FROM PUBLIC;
