-- Install under migration authority. Convert keys and receipts for the same
-- source tenant before converting the closed ledger, with legacy writers fenced.
CREATE FUNCTION ixway_scope.current_settlement_scope()
RETURNS TABLE (tenant_id uuid, storage_era bigint, chain_id text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT b.tenant_id, b.storage_era,
    concat('shared/v1:', b.tenant_id, ':', b.storage_era, ':', b.cell_id, ':', b.boot_id)
  FROM ixway_scope.current_bindings b
  WHERE b.ticket_id = left(current_setting('ixway_scope.ticket', true), 36)
    AND b.tenant_id = ixway_scope.current_tenant()
    AND b.can_write AND b.purpose = 'request_settle'
$$;
-- statement
CREATE FUNCTION ixway_scope.current_work_scope()
RETURNS TABLE (tenant_id uuid, storage_era bigint, cell_id uuid, boot_id uuid,
  assignment_id uuid, authority_epoch bigint, generation bigint, purpose text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT b.tenant_id, b.storage_era, b.cell_id, b.boot_id, b.assignment_id,
    b.authority_epoch, b.generation, b.purpose
  FROM ixway_scope.current_bindings b
  WHERE b.ticket_id = left(current_setting('ixway_scope.ticket', true), 36)
    AND b.tenant_id = ixway_scope.current_tenant()
    AND b.can_write AND b.purpose IN ('request_dispatch', 'request_settle')
$$;
-- statement
CREATE FUNCTION ixway_scope.require_settlement_receipt() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT FROM public.usage_receipts
    WHERE tenant_id = NEW.tenant_id AND id = NEW.id
      AND payload->>'ledger_hash' = encode(NEW.row_hash, 'hex')
  ) THEN
    RAISE EXCEPTION 'settlement requires its own tenant receipt' USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.guard_dispatch_claim() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF current_setting('fsync') <> 'on' OR current_setting('full_page_writes') <> 'on'
    OR current_setting('synchronous_commit') <> 'on' OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'dispatch requires durable primary storage' USING ERRCODE = '55000';
  END IF;
  IF NOT EXISTS (SELECT FROM public.virtual_keys k JOIN public.projects p
    ON (p.tenant_id, p.id) = (k.tenant_id, k.project_id)
    WHERE (k.tenant_id, k.project_id, k.id, k.credential_version) =
      (NEW.tenant_id, NEW.project_id, NEW.key_id, NEW.credential_version)
    AND p.status = 'active' AND k.status = 'active' AND k.custody_kind = 'legacy' AND k.role IS NULL
    AND (k.expires_at IS NULL OR k.expires_at > timezone('UTC', statement_timestamp())))
    OR EXISTS (SELECT FROM public.gateway_requests WHERE (tenant_id,id)=(NEW.tenant_id,NEW.id))
    OR EXISTS (SELECT FROM public.usage_receipts WHERE (tenant_id,id)=(NEW.tenant_id,NEW.id)) THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.guard_claimed_ledger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF EXISTS (SELECT FROM public.tenant_dispatch_claims c
    WHERE (c.tenant_id, c.id) = (NEW.tenant_id, NEW.id)
      AND (c.storage_era, c.project_id, c.key_id) IS DISTINCT FROM
          (NEW.tenant_storage_era, NEW.project_id, NEW.virtual_key_id)) THEN
    RAISE EXCEPTION 'ledger disagrees with original dispatch claim' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.reject_ledger_owner_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'settlement ownership is immutable' USING ERRCODE = '23514';
END
$$;
-- statement
CREATE FUNCTION ixway_scope.convert_settlement(
  source_installation uuid, destination_tenant uuid, writer name
) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
SET row_security = off
AS $$
BEGIN
  LOCK TABLE public.installation_identity, ixway_scope.assignments IN SHARE MODE;
  LOCK TABLE public.projects, public.virtual_keys, public.usage_receipts,
    public.gateway_requests IN ACCESS EXCLUSIVE MODE;

  IF source_installation IS NULL OR destination_tenant IS NULL OR NOT EXISTS (
    SELECT FROM public.installation_identity WHERE singleton AND id = source_installation
  ) OR EXISTS (SELECT FROM ixway_scope.assignments)
    OR EXISTS (SELECT FROM public.projects WHERE tenant_id <> destination_tenant)
    OR EXISTS (SELECT FROM public.virtual_keys WHERE tenant_id <> destination_tenant)
    OR EXISTS (SELECT FROM public.usage_receipts WHERE tenant_id <> destination_tenant) THEN
    RAISE EXCEPTION 'settlement requires one source mapping across the converted tables'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c
    WHERE c.oid IN ('public.projects'::regclass, 'public.virtual_keys'::regclass,
      'public.usage_receipts'::regclass)
      AND NOT (c.relrowsecurity AND c.relforcerowsecurity)
  ) THEN
    RAISE EXCEPTION 'settlement requires forced row security on projects, keys and receipts'
      USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT FROM pg_roles r
    WHERE r.rolname = writer AND r.rolcanlogin
      AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member = r.oid)
      AND NOT EXISTS (
        SELECT FROM pg_database WHERE datname = current_database() AND datdba = r.oid
      )
      AND NOT EXISTS (
        SELECT FROM pg_class c WHERE c.oid IN ('public.gateway_requests'::regclass,
          'public.usage_receipts'::regclass) AND c.relowner = r.oid
      )
      AND NOT pg_catalog.has_any_column_privilege(r.oid, 'public.usage_receipts', 'SELECT, INSERT, UPDATE, REFERENCES')
      AND NOT pg_catalog.has_table_privilege(r.oid, 'public.usage_receipts', 'DELETE, TRUNCATE')
  ) THEN
    RAISE EXCEPTION 'settlement requires a separate restricted writer login' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT FROM pg_class c, LATERAL aclexplode(c.relacl) acl
     WHERE c.oid = 'public.gateway_requests'::regclass AND acl.grantee <> c.relowner
  ) OR EXISTS (
    SELECT FROM pg_attribute a, LATERAL aclexplode(a.attacl)
     WHERE a.attrelid = 'public.gateway_requests'::regclass
  ) OR EXISTS (SELECT FROM pg_policy WHERE polrelid = 'public.gateway_requests'::regclass) THEN
    RAISE EXCEPTION 'settlement ledger has existing privileges or policies to reconcile'
      USING ERRCODE = '22023';
  END IF;

  -- The defaults map existing rows without rewriting their signed fields.
  EXECUTE format('ALTER TABLE public.gateway_requests ADD COLUMN tenant_id uuid NOT NULL DEFAULT %L::uuid',
    destination_tenant);
  ALTER TABLE public.gateway_requests
    ADD COLUMN tenant_storage_era bigint NOT NULL DEFAULT 0,
    ADD COLUMN settlement_fingerprint bytea,
    ALTER COLUMN tenant_id DROP DEFAULT;
  ALTER TABLE public.gateway_requests ALTER COLUMN tenant_storage_era DROP DEFAULT,
    ADD CONSTRAINT gateway_requests_settlement_identity CHECK (
      (tenant_storage_era = 0 AND settlement_fingerprint IS NULL) OR
      (tenant_storage_era > 0 AND octet_length(settlement_fingerprint) IS NOT DISTINCT FROM 32
        AND virtual_key_id IS NOT NULL AND derived_session_id IS NULL
        AND derived_agent_id IS NULL AND prefix_parent_id IS NULL)
    );

  ALTER TABLE public.virtual_keys ADD CONSTRAINT virtual_keys_tenant_project_id_key
    UNIQUE (tenant_id, project_id, id);
  ALTER TABLE public.gateway_requests
    ADD CONSTRAINT gateway_requests_tenant_project_fkey FOREIGN KEY (tenant_id, project_id)
      REFERENCES public.projects (tenant_id, id),
    ADD CONSTRAINT gateway_requests_tenant_key_project_fkey
      FOREIGN KEY (tenant_id, project_id, virtual_key_id)
      REFERENCES public.virtual_keys (tenant_id, project_id, id);

  CREATE TABLE public.tenant_dispatch_claims (
    tenant_id uuid NOT NULL, id uuid NOT NULL, storage_era bigint NOT NULL,
    cell_id uuid NOT NULL, boot_id uuid NOT NULL, assignment_id uuid NOT NULL,
    authority_epoch bigint NOT NULL, generation bigint NOT NULL,
    project_id uuid NOT NULL, key_id uuid NOT NULL,
    credential_version bigint NOT NULL CHECK (credential_version > 0),
    accepted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
    PRIMARY KEY (tenant_id, id),
    FOREIGN KEY (tenant_id, project_id, key_id)
      REFERENCES public.virtual_keys (tenant_id, project_id, id)
  );
  CREATE TRIGGER tenant_claimed_ledger BEFORE INSERT ON public.gateway_requests
    FOR EACH ROW EXECUTE FUNCTION ixway_scope.guard_claimed_ledger();
  CREATE POLICY claim_owner_lookup ON public.tenant_dispatch_claims FOR SELECT TO CURRENT_USER
    USING (true);
  ALTER TABLE public.tenant_dispatch_claims ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.tenant_dispatch_claims FORCE ROW LEVEL SECURITY;
  EXECUTE format('CREATE POLICY work_lookup ON public.tenant_dispatch_claims FOR SELECT TO %I
    USING ((tenant_id, storage_era) = (SELECT tenant_id, storage_era FROM ixway_scope.current_work_scope()))', writer);
  EXECUTE format('CREATE POLICY work_claim ON public.tenant_dispatch_claims FOR INSERT TO %I
    WITH CHECK ((tenant_id, storage_era, cell_id, boot_id, assignment_id, authority_epoch, generation) =
      (SELECT tenant_id, storage_era, cell_id, boot_id, assignment_id, authority_epoch, generation
       FROM ixway_scope.current_work_scope() WHERE purpose = ''request_dispatch''))', writer);
  EXECUTE format('GRANT SELECT, INSERT (tenant_id, id, storage_era, cell_id, boot_id,
    assignment_id, authority_epoch, generation, project_id, key_id, credential_version)
    ON public.tenant_dispatch_claims TO %I', writer);
  EXECUTE format('GRANT EXECUTE ON FUNCTION ixway_scope.current_work_scope() TO %I', writer);

  -- The trigger owner may check existing evidence and key status for this bound tenant.
  CREATE POLICY dispatch_guard_key ON public.virtual_keys FOR SELECT TO CURRENT_USER
    USING (tenant_id = (SELECT ixway_scope.current_tenant()));
  CREATE POLICY dispatch_guard_project ON public.projects FOR SELECT TO CURRENT_USER
    USING (tenant_id = (SELECT ixway_scope.current_tenant()));
  CREATE POLICY dispatch_guard_ledger ON public.gateway_requests FOR SELECT TO CURRENT_USER
    USING (tenant_id = (SELECT ixway_scope.current_tenant()));
  CREATE POLICY dispatch_guard_receipt ON public.usage_receipts FOR SELECT TO CURRENT_USER
    USING (tenant_id = (SELECT ixway_scope.current_tenant()));
  CREATE TRIGGER guard_dispatch_claim BEFORE INSERT ON public.tenant_dispatch_claims
    FOR EACH ROW EXECUTE FUNCTION ixway_scope.guard_dispatch_claim();

  DROP INDEX public.gateway_requests_chain_id_chain_seq_index;
  DROP INDEX public.gateway_requests_idempotency_key_index;
  CREATE UNIQUE INDEX gateway_requests_tenant_chain_index
    ON public.gateway_requests (tenant_id, chain_id, chain_seq);
  CREATE UNIQUE INDEX gateway_requests_tenant_idempotency_index
    ON public.gateway_requests (tenant_id, idempotency_key);

  CREATE TRIGGER tenant_settlement_owner_immutable BEFORE UPDATE ON public.gateway_requests
    FOR EACH ROW WHEN ((OLD.tenant_id, OLD.tenant_storage_era, OLD.settlement_fingerprint)
      IS DISTINCT FROM (NEW.tenant_id, NEW.tenant_storage_era, NEW.settlement_fingerprint))
    EXECUTE FUNCTION ixway_scope.reject_ledger_owner_change();
  CREATE CONSTRAINT TRIGGER tenant_settlement_receipt_required AFTER INSERT ON public.gateway_requests
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.tenant_storage_era > 0)
    EXECUTE FUNCTION ixway_scope.require_settlement_receipt();

  EXECUTE format('CREATE POLICY tenant_settlement_lookup ON public.gateway_requests FOR SELECT TO %I
    USING (tenant_id = (SELECT tenant_id FROM ixway_scope.current_settlement_scope()))', writer);
  EXECUTE format('CREATE POLICY tenant_settlement_append ON public.gateway_requests FOR INSERT TO %I
    WITH CHECK ((tenant_id, tenant_storage_era, chain_id) =
      (SELECT tenant_id, storage_era, chain_id FROM ixway_scope.current_settlement_scope()))', writer);
  ALTER TABLE public.gateway_requests ENABLE ROW LEVEL SECURITY;
  ALTER TABLE public.gateway_requests FORCE ROW LEVEL SECURITY;

  EXECUTE format('CREATE POLICY tenant_settlement_receipt_lookup ON public.usage_receipts FOR SELECT TO %I
    USING (tenant_id = (SELECT tenant_id FROM ixway_scope.current_settlement_scope()))', writer);
  EXECUTE format('CREATE POLICY tenant_settlement_receipt_append ON public.usage_receipts FOR INSERT TO %I
    WITH CHECK (tenant_id = (SELECT tenant_id FROM ixway_scope.current_settlement_scope())
      AND acknowledged_at IS NULL AND EXISTS (
        SELECT FROM public.gateway_requests AS request
        WHERE request.tenant_id = usage_receipts.tenant_id AND request.id = usage_receipts.id
          AND request.tenant_storage_era = (SELECT storage_era FROM ixway_scope.current_settlement_scope())
          AND payload->>''ledger_hash'' = encode(request.row_hash, ''hex'')))', writer);

  EXECUTE format('GRANT USAGE ON SCHEMA public, ixway_scope TO %I', writer);
  EXECUTE format('GRANT EXECUTE ON FUNCTION
    ixway_scope.bind(text, uuid, uuid, uuid, uuid, bigint, bigint, bigint, text, bigint),
    ixway_scope.current_settlement_scope() TO %I', writer);
  EXECUTE format('GRANT SELECT (tenant_id, tenant_storage_era, id, idempotency_key, chain_seq,
    chain_id, row_hash, settlement_fingerprint), INSERT ON public.gateway_requests TO %I', writer);
  EXECUTE format('GRANT SELECT (tenant_id, id, digest),
    INSERT (tenant_id, id, payload, digest, inserted_at) ON public.usage_receipts TO %I', writer);
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.current_settlement_scope(), ixway_scope.current_work_scope(),
  ixway_scope.require_settlement_receipt(), ixway_scope.guard_dispatch_claim(), ixway_scope.guard_claimed_ledger(), ixway_scope.reject_ledger_owner_change(),
  ixway_scope.convert_settlement(uuid, uuid, name) FROM PUBLIC;
