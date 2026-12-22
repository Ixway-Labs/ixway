-- Install on the converted candidate under its migration owner, in one transaction.
-- Serving roles can execute the scoped operations. Only provisioning owns route policy.
-- The native project grant, effective expiry, custody and external binding are checked here
-- for both the finite snapshot and the durable claim. Managed mode additionally requires a
-- live, boot-bound external eligibility proof; a persisted directory row cannot renew it.
CREATE VIEW ixway_scope.inference_key_custody AS
SELECT k.tenant_id,k.id AS key_id,k.custody_kind,k.owner_user_id,k.service_custodian_user_id,k.application_id,
  o.mode,m.membership_generation,
  least(k.expires_at AT TIME ZONE 'UTC',
    CASE WHEN k.custody_kind IN ('personal','service') AND k.expires_at IS NOT NULL THEN
      (coalesce(k.expiry_policy_started_at,k.inserted_at) + make_interval(days=>p.credential_max_days)) AT TIME ZONE 'UTC' END,
    CASE WHEN u.role NOT IN ('operator','owner') THEN g.expires_at AT TIME ZONE 'UTC' END) AS valid_until
FROM public.virtual_keys k JOIN ixway_scope.inference_organizations o USING(tenant_id)
JOIN public.projects p ON (p.tenant_id,p.id)=(k.tenant_id,k.project_id)
LEFT JOIN public.users u ON (u.tenant_id,u.id)=(k.tenant_id,coalesce(k.owner_user_id,k.service_custodian_user_id))
LEFT JOIN public.account_access_grants g ON (g.tenant_id,g.project_id,g.user_id)=(k.tenant_id,k.project_id,u.id)
LEFT JOIN public.managed_authority_principals m ON (m.tenant_id,m.user_id)=(k.tenant_id,u.id)
LEFT JOIN public.external_identities e ON (e.tenant_id,e.id,e.user_id)=(m.tenant_id,m.binding_id,m.user_id)
WHERE k.role IS NULL AND k.status='active' AND p.status='active' AND (
  (k.custody_kind IN ('legacy','system') AND k.owner_user_id IS NULL AND k.service_custodian_user_id IS NULL AND k.application_id IS NULL
   AND (k.custody_kind='system' OR o.mode='standalone'))
  OR ((k.custody_kind='personal' AND u.status='active' AND k.owner_user_id IS NOT NULL AND k.service_custodian_user_id IS NULL AND k.application_id IS NULL)
    OR (k.custody_kind='service' AND u.status IN ('active','suspended') AND k.service_custodian_user_id IS NOT NULL AND k.owner_user_id IS NULL))
    AND (u.role IN ('operator','owner') OR (g.role IN ('member','project_admin') AND (g.expires_at IS NULL OR g.expires_at>timezone('UTC',statement_timestamp()))))
    AND (o.mode='standalone' OR (u.identity_source='external' AND e.status='active' AND m.eligible AND m.membership_generation>0))
);
-- statement
CREATE FUNCTION ixway_scope.inference_lineage() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT encode(sha256(int8send(system_identifier) || oidsend(d.oid) || timestamptz_send(pg_postmaster_start_time())
    || convert_to(substr(pg_walfile_name(pg_current_wal_insert_lsn()),1,8),'UTF8')), 'hex')
  FROM pg_control_system(), pg_database d WHERE d.datname=current_database() AND NOT pg_is_in_recovery()
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.inference_lineage() FROM PUBLIC;
-- statement
-- This record outlives route removal. Restoring an earlier database must never
-- make the copied tenant era or its missing post-backup reservations spendable.
CREATE TABLE ixway_scope.inference_eras (
  tenant_id uuid NOT NULL, storage_era bigint NOT NULL CHECK (storage_era > 0),
  database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(), PRIMARY KEY (tenant_id,storage_era)
);
-- statement
ALTER TABLE ixway_scope.inference_eras ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_eras FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_era_owner ON ixway_scope.inference_eras TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE TABLE ixway_scope.inference_routes (
  tenant_id uuid NOT NULL, storage_era bigint NOT NULL CHECK (storage_era > 0),
  project_id uuid NOT NULL, key_id uuid NOT NULL, id uuid NOT NULL DEFAULT gen_random_uuid(),
  credential_version bigint NOT NULL, project_revision bigint NOT NULL,
  backend text NOT NULL CHECK (length(backend) BETWEEN 1 AND 128),
  model text NOT NULL CHECK (length(model) BETWEEN 1 AND 256),
  origin text NOT NULL CHECK (length(origin) BETWEEN 1 AND 512),
  credential_ref text NOT NULL CHECK (length(credential_ref) BETWEEN 1 AND 256),
  input_usd_per_million numeric(16,6) NOT NULL CHECK (input_usd_per_million > 0 AND input_usd_per_million < 1000000),
  output_usd_per_million numeric(16,6) NOT NULL CHECK (output_usd_per_million > 0 AND output_usd_per_million < 1000000),
  allowance_micro bigint NOT NULL CHECK (allowance_micro > 0),
  max_output_tokens integer NOT NULL CHECK (max_output_tokens BETWEEN 1 AND 1000000),
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (tenant_id, storage_era, key_id), UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id,storage_era) REFERENCES ixway_scope.inference_eras,
  FOREIGN KEY (tenant_id, project_id, key_id) REFERENCES public.virtual_keys(tenant_id, project_id, id)
);
-- statement
-- A changed destination, tariff, credential or limit always gets a new identity.
CREATE FUNCTION ixway_scope.revise_inference_route() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  NEW.id := gen_random_uuid();
  RETURN NEW;
END
$$;
-- statement
CREATE TRIGGER revise_inference_route BEFORE UPDATE ON ixway_scope.inference_routes
FOR EACH ROW EXECUTE FUNCTION ixway_scope.revise_inference_route();
-- statement
CREATE TABLE ixway_scope.inference_reservations (
  tenant_id uuid NOT NULL, id uuid NOT NULL, key_id uuid NOT NULL, route_id uuid NOT NULL,
  model text NOT NULL, backend text NOT NULL,
  database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(),
  custody_kind text NOT NULL, subject_id uuid, application_id uuid, authority_mode text NOT NULL, member_generation bigint,
  input_rate numeric(16,6) NOT NULL, output_rate numeric(16,6) NOT NULL,
  input_bytes integer NOT NULL, output_tokens integer NOT NULL, reserved_micro bigint NOT NULL,
  accepted_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (tenant_id, id),
  FOREIGN KEY (tenant_id, id) REFERENCES public.tenant_dispatch_claims(tenant_id, id) DEFERRABLE INITIALLY DEFERRED
);
-- statement
CREATE INDEX inference_reservations_key_time ON ixway_scope.inference_reservations(tenant_id, key_id, accepted_at);
-- statement
CREATE INDEX tenant_dispatch_claims_key ON public.tenant_dispatch_claims(tenant_id, key_id, accepted_at);
-- statement
CREATE FUNCTION ixway_scope.inference_scope(required_purpose text)
RETURNS TABLE (tenant_id uuid, storage_era bigint, cell_id uuid, boot_id uuid, assignment_id uuid, authority_epoch bigint, generation bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT b.tenant_id, b.storage_era, b.cell_id, b.boot_id, b.assignment_id, b.authority_epoch, b.generation
  FROM ixway_scope.current_bindings b JOIN ixway_scope.inference_eras e USING(tenant_id,storage_era)
  WHERE e.database_lineage=(SELECT ixway_scope.inference_lineage()) AND b.tenant_id = ixway_scope.current_tenant()
    AND b.ticket_id = left(current_setting('ixway_scope.ticket', true), 36)
    AND b.purpose = required_purpose AND b.can_write = (required_purpose IN ('request_dispatch','inference_fence','inference_tenant_fence','usage_receipt_acknowledge'))
$$;
-- statement
-- These owner-only relations are reached through the functions below. In particular a
-- runtime login cannot update an allowance or read another assignment's route.
ALTER TABLE ixway_scope.inference_routes ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_routes FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_route_owner ON ixway_scope.inference_routes TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
ALTER TABLE ixway_scope.inference_reservations ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_reservations FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_reservation_owner ON ixway_scope.inference_reservations TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
-- The account survives route expiry and rotation. Enrolling a key with existing
-- custody requires reconciliation before its allowance can be made spendable.
CREATE TABLE ixway_scope.inference_accounts (
  tenant_id uuid NOT NULL, key_id uuid NOT NULL, reserved_micro numeric NOT NULL DEFAULT 0,
  database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(),
  PRIMARY KEY (tenant_id,key_id)
);
-- statement
ALTER TABLE ixway_scope.inference_accounts ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_accounts FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_account_owner ON ixway_scope.inference_accounts TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE FUNCTION ixway_scope.enroll_inference_key() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET row_security = off AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || NEW.tenant_id::text, 0));
  INSERT INTO ixway_scope.inference_eras (tenant_id,storage_era)
    SELECT NEW.tenant_id,NEW.storage_era WHERE NOT EXISTS (SELECT FROM ixway_scope.inference_eras
      WHERE tenant_id=NEW.tenant_id AND (storage_era>=NEW.storage_era OR database_lineage<>ixway_scope.inference_lineage()))
    ON CONFLICT DO NOTHING;
  IF NOT EXISTS (SELECT FROM ixway_scope.inference_eras WHERE (tenant_id,storage_era)=(NEW.tenant_id,NEW.storage_era)
      AND database_lineage=ixway_scope.inference_lineage()) THEN
    RAISE EXCEPTION 'inference requires a current enrolled storage era' USING ERRCODE='23514';
  END IF;
  INSERT INTO ixway_scope.inference_accounts (tenant_id,key_id) VALUES (NEW.tenant_id,NEW.key_id)
    ON CONFLICT DO NOTHING;
  IF FOUND AND (EXISTS (SELECT FROM public.tenant_dispatch_claims WHERE tenant_id=NEW.tenant_id AND key_id=NEW.key_id)
    OR EXISTS (SELECT FROM public.gateway_requests WHERE tenant_id=NEW.tenant_id AND virtual_key_id=NEW.key_id)) THEN
    RAISE EXCEPTION 'existing key custody must be reconciled before enrollment' USING ERRCODE='23514';
  END IF;
  IF NOT EXISTS (SELECT FROM ixway_scope.inference_accounts WHERE (tenant_id,key_id)=(NEW.tenant_id,NEW.key_id)
    AND database_lineage=ixway_scope.inference_lineage()) THEN
    RAISE EXCEPTION 'a restored key allocation cannot be re-enrolled' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE TRIGGER enroll_inference_key BEFORE INSERT OR UPDATE ON ixway_scope.inference_routes
FOR EACH ROW EXECUTE FUNCTION ixway_scope.enroll_inference_key();
-- statement
-- The same native envelope and reservation history fence projection and durable claim.
CREATE VIEW ixway_scope.inference_authority AS
SELECT r.*, k.key_hash, c.custody_kind, coalesce(c.owner_user_id,c.service_custodian_user_id) AS subject_id,
  c.application_id, c.mode, c.membership_generation, least(c.valid_until, r.expires_at) AS valid_until,
  least(r.allowance_micro, floor(1000000 * k.budget_usd), floor(1000000 * p.credential_budget_usd))
    - account.reserved_micro AS available_micro,
  least(k.rpm_limit, p.credential_rpm_limit) - held.recent_calls AS remaining_calls,
  least(k.tpm_limit, p.credential_tpm_limit) - held.recent_tokens AS remaining_tokens
FROM ixway_scope.inference_routes r
JOIN public.virtual_keys k ON (k.tenant_id,k.project_id,k.id,k.credential_version) =
  (r.tenant_id,r.project_id,r.key_id,r.credential_version)
JOIN public.projects p ON (p.tenant_id,p.id,p.revision)=(r.tenant_id,r.project_id,r.project_revision)
JOIN ixway_scope.inference_key_custody c ON (c.tenant_id,c.key_id)=(r.tenant_id,r.key_id)
JOIN ixway_scope.inference_accounts account ON (account.tenant_id,account.key_id)=(r.tenant_id,r.key_id)
CROSS JOIN LATERAL (
  SELECT count(*) AS recent_calls, coalesce(sum(v.input_bytes + v.output_tokens), 0) AS recent_tokens
  FROM ixway_scope.inference_reservations v WHERE (v.tenant_id,v.key_id)=(r.tenant_id,r.key_id)
    AND v.accepted_at > statement_timestamp() - interval '60 seconds'
) held
WHERE least(c.valid_until,r.expires_at) > statement_timestamp()
  AND (p.allowed_models IS NULL OR r.backend || '/' || r.model = ANY(p.allowed_models))
  AND k.default_intent IS NULL AND p.default_intent IS NULL
  AND k.allowed_intents IS NULL AND p.credential_allowed_intents IS NULL;
-- statement
CREATE FUNCTION ixway_scope.inference_snapshot(row_limit integer)
RETURNS TABLE (key_hash bytea, key_id text, project_id text, credential_version bigint, route_id text,
  backend text, model text, origin text, credential_ref text, input_rate numeric, output_rate numeric,
  max_output integer, expires bigint, available numeric, calls bigint, tokens bigint,
  custody_kind text, subject_id text, application_id text, mode text, member_generation bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT a.key_hash, a.key_id::text, a.project_id::text, a.credential_version, a.id::text,
    a.backend, a.model, a.origin, a.credential_ref, a.input_usd_per_million, a.output_usd_per_million,
    a.max_output_tokens, floor(extract(epoch FROM a.valid_until))::bigint,
    a.available_micro, a.remaining_calls, a.remaining_tokens::bigint, a.custody_kind, a.subject_id::text,
    a.application_id::text, a.mode, a.membership_generation
  FROM ixway_scope.inference_scope('inference_snapshot') s
  JOIN ixway_scope.inference_authority a USING (tenant_id, storage_era)
  LIMIT greatest(0, least(row_limit, 10001))
$$;
-- statement
-- Called inside a short worker transaction. A single operation commits the reservation
-- and the original durable dispatch claim or neither. No relay runs before commit.
CREATE FUNCTION ixway_scope.admit_inference(route uuid, request_id uuid, project uuid, key uuid,
  version bigint, input_size integer, output_cap integer, member_generation bigint) RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  s record;
  a record;
  amount numeric;
BEGIN
  SELECT * INTO s FROM ixway_scope.inference_scope('request_dispatch');
  IF NOT FOUND OR request_id IS NULL OR input_size NOT BETWEEN 1 AND 1048576 OR output_cap NOT BETWEEN 1 AND 1000000
    OR input_size IS NULL OR output_cap IS NULL OR current_setting('transaction_isolation') <> 'read committed'
    THEN RETURN false; END IF;
  -- Serialize with existing admission and settlement workers. Lock the policy row against rotation.
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || s.tenant_id::text, 0));
  PERFORM pg_advisory_xact_lock_shared(hashtextextended('ixway:inference:boot:' || s.cell_id::text || ':' || s.boot_id::text, 0));
  IF ixway_scope.inference_closed(s.tenant_id,s.storage_era,s.cell_id,s.boot_id,s.assignment_id,s.authority_epoch,s.generation)
    THEN RETURN false; END IF;
  PERFORM FROM ixway_scope.inference_routes r WHERE (r.tenant_id,r.storage_era,r.id) =
    (s.tenant_id,s.storage_era,route) FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  SELECT * INTO a FROM ixway_scope.inference_authority r WHERE (r.tenant_id,r.storage_era,r.id,r.project_id,r.key_id,r.credential_version) =
    (s.tenant_id,s.storage_era,route,project,key,version);
  IF NOT FOUND THEN RETURN false; END IF;
  IF (CASE WHEN a.mode='managed' AND a.custody_kind IN ('personal','service') THEN a.membership_generation ELSE NULL END)
    IS DISTINCT FROM member_generation THEN RETURN false; END IF;
  amount := ceil(input_size * a.input_usd_per_million + output_cap * a.output_usd_per_million);
  IF output_cap > a.max_output_tokens OR amount > a.available_micro OR a.remaining_calls < 1
    OR a.remaining_tokens < input_size + output_cap THEN RETURN false; END IF;

  INSERT INTO ixway_scope.inference_reservations
    (tenant_id,id,key_id,route_id,model,backend,input_bytes,output_tokens,reserved_micro,custody_kind,subject_id,application_id,authority_mode,member_generation,input_rate,output_rate)
  VALUES (s.tenant_id,request_id,key,route,a.model,a.backend,input_size,output_cap,amount,a.custody_kind,a.subject_id,a.application_id,a.mode,member_generation,a.input_usd_per_million,a.output_usd_per_million)
  ON CONFLICT (tenant_id,id) DO NOTHING;
  IF NOT FOUND THEN RETURN false; END IF;
  INSERT INTO public.tenant_dispatch_claims
    (tenant_id,id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation,project_id,key_id,credential_version)
  VALUES (s.tenant_id,request_id,s.storage_era,s.cell_id,s.boot_id,s.assignment_id,s.authority_epoch,s.generation,project,key,version)
  ON CONFLICT (tenant_id,id) DO NOTHING;
  IF NOT FOUND THEN RAISE EXCEPTION 'dispatch refused' USING ERRCODE='23514'; END IF;
  UPDATE ixway_scope.inference_accounts SET reserved_micro = reserved_micro + amount
    WHERE tenant_id=s.tenant_id AND key_id=key;
  RETURN true;
END
$$;
-- statement
-- Previously supported legacy work retains its storage checks. Enrolled native
-- credentials must also have the reservation produced by the verified route.
CREATE OR REPLACE FUNCTION ixway_scope.guard_dispatch_claim() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
  IF current_setting('fsync') <> 'on' OR current_setting('full_page_writes') <> 'on'
    OR current_setting('synchronous_commit') <> 'on' OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'dispatch requires durable primary storage' USING ERRCODE='55000';
  END IF;
  IF NOT EXISTS (SELECT FROM public.virtual_keys k JOIN ixway_scope.inference_key_custody c
    ON (c.tenant_id,c.key_id)=(k.tenant_id,k.id)
    WHERE (k.tenant_id,k.project_id,k.id,k.credential_version)=(NEW.tenant_id,NEW.project_id,NEW.key_id,NEW.credential_version)
      AND (c.valid_until IS NULL OR c.valid_until > statement_timestamp()) AND (c.custody_kind='legacy' OR EXISTS
      (SELECT FROM ixway_scope.inference_reservations v WHERE (v.tenant_id,v.id,v.key_id)=(NEW.tenant_id,NEW.id,NEW.key_id))))
    OR EXISTS(SELECT FROM public.gateway_requests WHERE (tenant_id,id)=(NEW.tenant_id,NEW.id))
    OR EXISTS(SELECT FROM public.usage_receipts WHERE (tenant_id,id)=(NEW.tenant_id,NEW.id)) THEN RETURN NULL; END IF;
  RETURN NEW;
END
$$;
-- statement
-- The original dispatch guard still checks fsync, key status, receipt and ledger identity.
CREATE POLICY inference_claim_owner_insert ON public.tenant_dispatch_claims FOR INSERT TO CURRENT_USER
  WITH CHECK ((tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation) =
    (SELECT tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation
     FROM ixway_scope.current_work_scope() WHERE purpose='request_dispatch'));
-- statement
REVOKE ALL ON FUNCTION ixway_scope.revise_inference_route(), ixway_scope.inference_scope(text),
  ixway_scope.inference_snapshot(integer), ixway_scope.admit_inference(uuid,uuid,uuid,uuid,bigint,integer,integer,bigint) FROM PUBLIC;

-- statement
CREATE TABLE ixway_scope.inference_tenant_fences (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(),
  tenant_id uuid NOT NULL, storage_era bigint NOT NULL, cohort_size bigint NOT NULL DEFAULT 0,
  UNIQUE (tenant_id,storage_era), UNIQUE (id,tenant_id,storage_era)
);
-- statement
ALTER TABLE ixway_scope.inference_tenant_fences ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_tenant_fences FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_tenant_fence_owner ON ixway_scope.inference_tenant_fences TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
-- Provision these two logins outside the serving application. Neither can bind tenant SQL.
CREATE TABLE ixway_scope.inference_boot_controls (
  cell_id uuid NOT NULL, boot_id uuid NOT NULL, fencer name NOT NULL, witness name NOT NULL,
  expires_at timestamptz NOT NULL, database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(),
  PRIMARY KEY (cell_id,boot_id), CHECK (fencer<>witness)
);
-- statement
ALTER TABLE ixway_scope.inference_boot_controls ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_boot_controls FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_boot_control_owner ON ixway_scope.inference_boot_controls TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE TABLE ixway_scope.inference_boot_fences (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), cell_id uuid NOT NULL, boot_id uuid NOT NULL,
  database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(), cohort_size bigint NOT NULL DEFAULT 0,
  UNIQUE(cell_id,boot_id), UNIQUE(id,cell_id,boot_id)
);
-- statement
ALTER TABLE ixway_scope.inference_boot_fences ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_boot_fences FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_boot_fence_owner ON ixway_scope.inference_boot_fences TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE TABLE ixway_scope.inference_fences (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(), database_lineage text NOT NULL DEFAULT ixway_scope.inference_lineage(),
  tenant_id uuid NOT NULL, storage_era bigint NOT NULL,
  cell_id uuid NOT NULL, boot_id uuid NOT NULL, assignment_id uuid NOT NULL,
  authority_epoch bigint NOT NULL, generation bigint NOT NULL,
  tenant_fence_id uuid, boot_fence_id uuid,
  FOREIGN KEY (boot_fence_id,cell_id,boot_id) REFERENCES ixway_scope.inference_boot_fences(id,cell_id,boot_id),
  FOREIGN KEY (tenant_fence_id,tenant_id,storage_era) REFERENCES ixway_scope.inference_tenant_fences(id,tenant_id,storage_era),
  UNIQUE (tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation)
);
-- statement
ALTER TABLE ixway_scope.inference_fences ENABLE ROW LEVEL SECURITY;
-- statement
ALTER TABLE ixway_scope.inference_fences FORCE ROW LEVEL SECURITY;
-- statement
CREATE POLICY inference_fence_owner ON ixway_scope.inference_fences TO CURRENT_USER USING (true) WITH CHECK (true);
-- statement
CREATE FUNCTION ixway_scope.inference_closed(t uuid,e bigint,c uuid,b uuid,a uuid,x bigint,g bigint) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT EXISTS (SELECT FROM ixway_scope.inference_boot_fences f WHERE (f.cell_id,f.boot_id)=(c,b))
    OR EXISTS (SELECT FROM ixway_scope.inference_tenant_fences f WHERE (f.tenant_id,f.storage_era)=(t,e))
    OR EXISTS (SELECT FROM ixway_scope.inference_fences f WHERE
      (f.tenant_id,f.storage_era,f.cell_id,f.boot_id,f.assignment_id,f.authority_epoch,f.generation)=(t,e,c,b,a,x,g))
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.inference_closed(uuid,bigint,uuid,uuid,uuid,bigint,bigint) FROM PUBLIC;
-- statement
CREATE FUNCTION ixway_scope.guard_enrolled_claim() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || NEW.tenant_id::text, 0));
  PERFORM pg_advisory_xact_lock_shared(hashtextextended('ixway:inference:boot:' || NEW.cell_id::text || ':' || NEW.boot_id::text, 0));
  IF ixway_scope.inference_closed(NEW.tenant_id,NEW.storage_era,NEW.cell_id,NEW.boot_id,NEW.assignment_id,NEW.authority_epoch,NEW.generation)
    OR (EXISTS (SELECT FROM ixway_scope.inference_accounts WHERE tenant_id=NEW.tenant_id AND key_id=NEW.key_id)
      AND NOT EXISTS (SELECT FROM ixway_scope.inference_reservations v WHERE
        (v.tenant_id,v.key_id,v.id)=(NEW.tenant_id,NEW.key_id,NEW.id))) THEN RETURN NULL; END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE TRIGGER guard_enrolled_claim BEFORE INSERT ON public.tenant_dispatch_claims
FOR EACH ROW EXECUTE FUNCTION ixway_scope.guard_enrolled_claim();
-- statement
CREATE FUNCTION ixway_scope.guard_enrolled_settlement() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || NEW.tenant_id::text, 0));
  IF EXISTS (SELECT FROM ixway_scope.inference_accounts WHERE tenant_id=NEW.tenant_id AND key_id=NEW.virtual_key_id)
    AND NOT EXISTS (SELECT FROM ixway_scope.inference_reservations v WHERE
      (v.tenant_id,v.key_id,v.id,v.model,v.backend)=(NEW.tenant_id,NEW.virtual_key_id,NEW.id,NEW.resolved_model,NEW.backend_id)
      AND v.database_lineage=ixway_scope.inference_lineage()) THEN
    RAISE EXCEPTION 'missing original inference reservation' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.guard_inference_receipt() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
  v record;
BEGIN
  SELECT * INTO v FROM ixway_scope.inference_reservations WHERE tenant_id=NEW.tenant_id AND id=NEW.id;
  IF FOUND AND (NEW.payload->>'key_id',NEW.payload->>'custody_kind',NEW.payload->>'user_id',NEW.payload->>'application_id')
    IS DISTINCT FROM (v.key_id::text,v.custody_kind,v.subject_id::text,v.application_id::text) THEN
    RAISE EXCEPTION 'receipt custody differs from original inference admission' USING ERRCODE='23514';
  END IF;
  RETURN NEW;
END
$$;
-- statement
CREATE TRIGGER inference_receipt_custody BEFORE INSERT ON public.usage_receipts
FOR EACH ROW EXECUTE FUNCTION ixway_scope.guard_inference_receipt();
-- statement
REVOKE ALL ON FUNCTION ixway_scope.guard_inference_receipt() FROM PUBLIC;
-- statement
CREATE TRIGGER guard_enrolled_settlement BEFORE INSERT ON public.gateway_requests
FOR EACH ROW EXECUTE FUNCTION ixway_scope.guard_enrolled_settlement();
-- statement
CREATE FUNCTION ixway_scope.fence_inference() RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  b record;
  fence_id uuid;
BEGIN
  SELECT * INTO b FROM ixway_scope.inference_scope('inference_fence');
  IF NOT FOUND THEN RETURN NULL; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || b.tenant_id::text, 0));
  INSERT INTO ixway_scope.inference_fences(tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation)
  VALUES(b.tenant_id,b.storage_era,b.cell_id,b.boot_id,b.assignment_id,b.authority_epoch,b.generation) ON CONFLICT DO NOTHING;
  SELECT id INTO fence_id FROM ixway_scope.inference_fences f WHERE f.database_lineage=ixway_scope.inference_lineage() AND
    (f.tenant_id,f.storage_era,f.cell_id,f.boot_id,f.assignment_id,f.authority_epoch,f.generation) =
    (b.tenant_id,b.storage_era,b.cell_id,b.boot_id,b.assignment_id,b.authority_epoch,b.generation);
  RETURN fence_id;
END
$$;
-- statement
-- The first fence freezes its member list. Newly issued assignments cannot claim work
-- in the fenced era. Old inactive boots with claims still belong to the original cohort.
CREATE FUNCTION ixway_scope.fence_inference_tenant() RETURNS uuid
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  s record;
  parent uuid;
  members bigint;
BEGIN
  SELECT * INTO s FROM ixway_scope.inference_scope('inference_tenant_fence');
  IF NOT FOUND OR current_setting('transaction_isolation') <> 'read committed' THEN RETURN NULL; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:settlement:' || s.tenant_id::text, 0));
  INSERT INTO ixway_scope.inference_tenant_fences(tenant_id,storage_era) VALUES(s.tenant_id,s.storage_era)
    ON CONFLICT DO NOTHING RETURNING id INTO parent;
  IF NOT FOUND THEN
    SELECT id INTO parent FROM ixway_scope.inference_tenant_fences f WHERE
      (f.tenant_id,f.storage_era)=(s.tenant_id,s.storage_era) AND f.database_lineage=ixway_scope.inference_lineage();
    RETURN parent;
  END IF;
  INSERT INTO ixway_scope.inference_fences(tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation,tenant_fence_id)
  SELECT s.tenant_id,s.storage_era,m.cell_id,m.boot_id,m.assignment_id,m.authority_epoch,m.generation,parent FROM (
    SELECT a.cell_id,a.boot_id,a.id AS assignment_id,a.authority_epoch,a.generation FROM ixway_scope.assignments a
    WHERE (a.tenant_id,a.storage_era)=(s.tenant_id,s.storage_era) AND a.active
    UNION
    SELECT c.cell_id,c.boot_id,c.assignment_id,c.authority_epoch,c.generation FROM public.tenant_dispatch_claims c
    WHERE (c.tenant_id,c.storage_era)=(s.tenant_id,s.storage_era)
  ) m ON CONFLICT (tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation)
    DO UPDATE SET tenant_fence_id=EXCLUDED.tenant_fence_id;
  GET DIAGNOSTICS members = ROW_COUNT;
  UPDATE ixway_scope.inference_tenant_fences SET cohort_size=members WHERE id=parent;
  RETURN parent;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.inference_fence_member(parent uuid, cell uuid, boot uuid, assignment uuid, epoch bigint, placement bigint)
RETURNS TABLE(cohort_size bigint, id text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT t.cohort_size, f.id::text FROM ixway_scope.inference_scope('inference_tenant_witness') s
  JOIN ixway_scope.inference_tenant_fences t USING(tenant_id,storage_era)
  JOIN ixway_scope.inference_fences f ON f.tenant_fence_id=t.id
  WHERE t.id=parent AND t.database_lineage=ixway_scope.inference_lineage()
    AND f.database_lineage=t.database_lineage AND (f.cell_id,f.boot_id,f.assignment_id,f.authority_epoch,f.generation)=
    (cell,boot,assignment,epoch,placement)
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.fence_inference_tenant(), ixway_scope.inference_fence_member(uuid,uuid,uuid,uuid,bigint,bigint) FROM PUBLIC;
-- statement
-- Boot management authority is explicit, independent of all tenant actors.
CREATE FUNCTION ixway_scope.inference_boot_authorized(cell uuid, boot uuid, writing boolean) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT EXISTS (SELECT FROM ixway_scope.inference_boot_controls b JOIN pg_roles r ON r.rolname=session_user
    WHERE (b.cell_id,b.boot_id)=(cell,boot) AND b.database_lineage=ixway_scope.inference_lineage()
      AND b.expires_at>clock_timestamp() AND (CASE WHEN writing THEN b.fencer ELSE b.witness END)=session_user
      AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=r.oid)
      AND NOT has_function_privilege(session_user,'ixway_scope.bind(text,uuid,uuid,uuid,uuid,bigint,bigint,bigint,text,bigint)','EXECUTE')
      AND NOT has_schema_privilege(session_user,'ixway_scope','CREATE')
      AND NOT EXISTS (SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE c.relkind IN ('r','p','v','m','f') AND (n.nspname='ixway_scope' OR
          (n.nspname='public' AND c.relname IN ('tenant_dispatch_claims','gateway_requests','usage_receipts')))
          AND (c.relowner=r.oid OR has_any_column_privilege(session_user,c.oid,'SELECT,INSERT,UPDATE,REFERENCES')
            OR has_table_privilege(session_user,c.oid,'DELETE,TRUNCATE,TRIGGER'))))
$$;
-- statement
CREATE FUNCTION ixway_scope.fence_inference_boot(cell uuid, boot uuid) RETURNS TABLE(id text,lineage text)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE parent uuid; members bigint;
BEGIN
  IF current_setting('transaction_isolation')<>'read committed' OR current_setting('synchronous_commit')<>'on'
    OR current_setting('fsync')<>'on' OR current_setting('full_page_writes')<>'on' OR pg_is_in_recovery()
    OR NOT ixway_scope.inference_boot_authorized(cell,boot,true) THEN RETURN; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('ixway:inference:boot:' || cell::text || ':' || boot::text,0));
  PERFORM FROM ixway_scope.inference_boot_controls bc WHERE (bc.cell_id,bc.boot_id)=(cell,boot) FOR SHARE;
  IF NOT ixway_scope.inference_boot_authorized(cell,boot,true) THEN RETURN; END IF;
  INSERT INTO ixway_scope.inference_boot_fences(cell_id,boot_id) VALUES(cell,boot)
    ON CONFLICT (cell_id,boot_id) DO NOTHING RETURNING inference_boot_fences.id INTO parent;
  IF FOUND THEN
    INSERT INTO ixway_scope.inference_fences(tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation,boot_fence_id)
      SELECT m.tenant_id,m.storage_era,cell,boot,m.assignment_id,m.authority_epoch,m.generation,parent FROM (
        SELECT a.tenant_id,a.storage_era,a.id AS assignment_id,a.authority_epoch,a.generation FROM ixway_scope.assignments a
        WHERE (a.cell_id,a.boot_id)=(cell,boot) AND a.active
        UNION
        SELECT c.tenant_id,c.storage_era,c.assignment_id,c.authority_epoch,c.generation FROM public.tenant_dispatch_claims c
        WHERE (c.cell_id,c.boot_id)=(cell,boot)
      ) m ORDER BY m.tenant_id,m.storage_era,m.assignment_id,m.authority_epoch,m.generation
      ON CONFLICT (tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation)
        DO UPDATE SET boot_fence_id=EXCLUDED.boot_fence_id;
    GET DIAGNOSTICS members=ROW_COUNT;
    UPDATE ixway_scope.inference_boot_fences f SET cohort_size=members WHERE f.id=parent;
  END IF;
  RETURN QUERY SELECT f.id::text,f.database_lineage FROM ixway_scope.inference_boot_fences f
    WHERE (f.cell_id,f.boot_id)=(cell,boot) AND f.database_lineage=ixway_scope.inference_lineage();
END
$$;
-- statement
CREATE FUNCTION ixway_scope.inference_boot_header(cell uuid,boot uuid,parent uuid) RETURNS TABLE(members bigint,lineage text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT f.cohort_size,f.database_lineage FROM ixway_scope.inference_boot_fences f WHERE (f.cell_id,f.boot_id,f.id)=(cell,boot,parent)
    AND f.database_lineage=ixway_scope.inference_lineage() AND ixway_scope.inference_boot_authorized(cell,boot,false)
$$;
-- statement
CREATE FUNCTION ixway_scope.inference_boot_member(parent uuid,cell uuid,boot uuid,assignment uuid,epoch bigint,placement bigint) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT f.id::text FROM ixway_scope.inference_scope('inference_boot_witness') s
  JOIN ixway_scope.inference_fences f USING(tenant_id,storage_era)
  WHERE (f.boot_fence_id,f.cell_id,f.boot_id,f.assignment_id,f.authority_epoch,f.generation)=(parent,cell,boot,assignment,epoch,placement)
    AND f.database_lineage=ixway_scope.inference_lineage()
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.inference_boot_authorized(uuid,uuid,boolean),ixway_scope.fence_inference_boot(uuid,uuid),
  ixway_scope.inference_boot_header(uuid,uuid,uuid),ixway_scope.inference_boot_member(uuid,uuid,uuid,uuid,bigint,bigint) FROM PUBLIC;
-- statement
CREATE FUNCTION ixway_scope.witness_inference(fence_id uuid, after_id uuid)
RETURNS TABLE(cell text, boot text, assignment text, tenant text, era bigint, epoch bigint, placement bigint,
  request_id text, project_id text, key_id text, row_hash bytea, payload jsonb, digest bytea)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT f.cell_id::text,f.boot_id::text,f.assignment_id::text,f.tenant_id::text,f.storage_era,f.authority_epoch,f.generation,
    c.id::text,c.project_id::text,c.key_id::text,g.row_hash,r.payload,r.digest
  FROM (
    SELECT f.* FROM ixway_scope.inference_scope('inference_witness') s
    JOIN ixway_scope.inference_fences f USING(tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation)
    WHERE f.id=fence_id
    UNION ALL
    SELECT f.* FROM ixway_scope.inference_scope('inference_tenant_witness') s
    JOIN ixway_scope.inference_fences f USING(tenant_id,storage_era)
    WHERE f.id=fence_id AND f.tenant_fence_id IS NOT NULL
    UNION ALL
    SELECT f.* FROM ixway_scope.inference_scope('inference_boot_witness') s
    JOIN ixway_scope.inference_fences f USING(tenant_id,storage_era)
    WHERE f.id=fence_id AND f.boot_fence_id IS NOT NULL
  ) f
  LEFT JOIN LATERAL (SELECT work.* FROM public.tenant_dispatch_claims work WHERE
    (work.tenant_id,work.storage_era,work.cell_id,work.boot_id,work.assignment_id,work.authority_epoch,work.generation) =
    (f.tenant_id,f.storage_era,f.cell_id,f.boot_id,f.assignment_id,f.authority_epoch,f.generation)
    AND (after_id IS NULL OR work.id > after_id) ORDER BY work.id LIMIT 128) c ON true
  LEFT JOIN ixway_scope.inference_reservations v ON (v.tenant_id,v.id,v.key_id)=(c.tenant_id,c.id,c.key_id)
    AND v.database_lineage=f.database_lineage
  LEFT JOIN public.gateway_requests g ON (g.tenant_id,g.tenant_storage_era,g.project_id,g.virtual_key_id,g.id,g.backend_id,g.resolved_model) =
    (c.tenant_id,c.storage_era,c.project_id,c.key_id,c.id,v.backend,v.model)
  LEFT JOIN public.usage_receipts r ON (r.tenant_id,r.id)=(g.tenant_id,g.id)
  WHERE f.id=fence_id AND f.database_lineage=ixway_scope.inference_lineage() ORDER BY c.id
$$;
-- statement
CREATE INDEX tenant_dispatch_claims_fence ON public.tenant_dispatch_claims
  (tenant_id,storage_era,cell_id,boot_id,assignment_id,authority_epoch,generation,id);
-- statement
REVOKE ALL ON FUNCTION ixway_scope.enroll_inference_key(),ixway_scope.guard_enrolled_claim(),
  ixway_scope.guard_enrolled_settlement(),ixway_scope.fence_inference(),ixway_scope.witness_inference(uuid,uuid) FROM PUBLIC;

-- statement
CREATE FUNCTION ixway_scope.pending_inference_receipts() RETURNS TABLE(tenant text,payload jsonb,digest bytea)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT s.tenant_id::text, packet.payload, packet.digest FROM ixway_scope.inference_scope('usage_receipt_read') s
  LEFT JOIN LATERAL (SELECT r.id,r.inserted_at,r.payload,r.digest FROM public.usage_receipts r
    JOIN public.gateway_requests g USING(tenant_id,id)
    JOIN ixway_scope.inference_reservations v USING(tenant_id,id)
    WHERE (r.tenant_id,g.tenant_storage_era)=(s.tenant_id,s.storage_era) AND r.acknowledged_at IS NULL
    ORDER BY r.inserted_at,r.id LIMIT 10) packet ON true ORDER BY packet.inserted_at,packet.id
$$;
-- statement
CREATE POLICY inference_receipt_owner_ack ON public.usage_receipts FOR UPDATE TO CURRENT_USER
  USING (tenant_id=(SELECT tenant_id FROM ixway_scope.inference_scope('usage_receipt_acknowledge')))
  WITH CHECK (tenant_id=(SELECT tenant_id FROM ixway_scope.inference_scope('usage_receipt_acknowledge')));
-- statement
CREATE FUNCTION ixway_scope.acknowledge_inference_receipts(items jsonb) RETURNS boolean
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
  scope record;
  matches bigint;
BEGIN
  SELECT * INTO scope FROM ixway_scope.inference_scope('usage_receipt_acknowledge');
  IF NOT FOUND OR jsonb_typeof(items) IS DISTINCT FROM 'array' THEN RETURN false; END IF;
  IF jsonb_array_length(items) NOT BETWEEN 1 AND 50 OR EXISTS (
    SELECT FROM jsonb_array_elements(items) v WHERE jsonb_typeof(v)<>'object'
      OR NOT (v ?& ARRAY['id','digest']) OR v-ARRAY['id','digest'] <> '{}'::jsonb
      OR (v->>'id') IS NULL OR (v->>'id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR (v->>'digest') IS NULL OR (v->>'digest') !~ '^[0-9a-f]{64}$') THEN RETURN false; END IF;
  -- Check the entire batch under row locks before changing any acknowledgement.
  -- Stable lock order permits overlapping, retryable deliveries.
  SELECT count(*) INTO matches FROM (SELECT r.id FROM public.usage_receipts r
    JOIN public.gateway_requests g USING(tenant_id,id)
    JOIN ixway_scope.inference_reservations v USING(tenant_id,id)
    WHERE (r.tenant_id,g.tenant_storage_era)=(scope.tenant_id,scope.storage_era)
      AND (r.id,r.digest) IN (SELECT (i->>'id')::uuid,decode(i->>'digest','hex') FROM jsonb_array_elements(items) i)
    ORDER BY r.id FOR UPDATE OF r) held;
  IF matches<>jsonb_array_length(items) THEN RETURN false; END IF;
  UPDATE public.usage_receipts r SET acknowledged_at=clock_timestamp()
    WHERE r.tenant_id=scope.tenant_id AND r.acknowledged_at IS NULL
      AND (r.id,r.digest) IN (SELECT (i->>'id')::uuid,decode(i->>'digest','hex') FROM jsonb_array_elements(items) i);
  RETURN true;
END
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.pending_inference_receipts(), ixway_scope.acknowledge_inference_receipts(jsonb) FROM PUBLIC;

-- statement
CREATE FUNCTION ixway_scope.unsettled_inference(after_id uuid) RETURNS TABLE(
  id text,cell text,boot text,assignment text,tenant text,era bigint,epoch bigint,placement bigint,
  project text,key text,version bigint,lineage text,kind text,subject text,app text,mode text,member_generation bigint,
  route text,model text,backend text,input_rate numeric,output_rate numeric,accepted_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
  SELECT c.id::text,c.cell_id::text,c.boot_id::text,c.assignment_id::text,c.tenant_id::text,c.storage_era,c.authority_epoch,c.generation,
    c.project_id::text,c.key_id::text,c.credential_version,v.database_lineage,v.custody_kind,v.subject_id::text,v.application_id::text,
    v.authority_mode,v.member_generation,v.route_id::text,v.model,v.backend,v.input_rate,v.output_rate,v.accepted_at
  FROM ixway_scope.inference_scope('inference_reconcile') s
  JOIN public.tenant_dispatch_claims c USING(tenant_id,storage_era) JOIN ixway_scope.inference_reservations v USING(tenant_id,id)
  WHERE (after_id IS NULL OR c.id>after_id) AND NOT EXISTS (SELECT FROM public.gateway_requests g
    JOIN public.usage_receipts r USING(tenant_id,id) WHERE (g.tenant_id,g.tenant_storage_era,g.id)=(c.tenant_id,c.storage_era,c.id))
  ORDER BY c.id LIMIT 100
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.unsettled_inference(uuid) FROM PUBLIC;

-- The inference composition uses dedicated logins in a populated application database.
-- Compare table and column grants in every application schema with this role’s contract.
-- Definer functions can confer their owner’s authority, so only the scoped operations are callable.
-- statement
CREATE FUNCTION ixway_scope.inference_role_ready(writing boolean) RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $$
  WITH allowed(role_writes,relation,operation,columns) AS (VALUES
    (false,'public.projects'::regclass,'SELECT',ARRAY['tenant_id','id','status']),
    (false,'public.virtual_keys'::regclass,'SELECT',ARRAY['tenant_id','id','project_id','key_hash','status','expires_at','credential_version']),
    (false,'public.usage_receipts'::regclass,'SELECT',ARRAY['tenant_id','id','payload','digest','inserted_at','acknowledged_at']),
    (true,'public.tenant_dispatch_claims'::regclass,'SELECT',NULL::text[]),
    (true,'public.tenant_dispatch_claims'::regclass,'INSERT',ARRAY['tenant_id','id','storage_era','cell_id','boot_id','assignment_id',
      'authority_epoch','generation','project_id','key_id','credential_version']),
    (true,'public.gateway_requests'::regclass,'INSERT',NULL::text[]),
    (true,'public.gateway_requests'::regclass,'SELECT',ARRAY['tenant_id','tenant_storage_era','id','idempotency_key','chain_seq',
      'chain_id','row_hash','settlement_fingerprint']),
    (true,'public.usage_receipts'::regclass,'INSERT',ARRAY['tenant_id','id','payload','digest','inserted_at']),
    (true,'public.usage_receipts'::regclass,'SELECT',ARRAY['tenant_id','id','digest'])
  ), relations AS MATERIALIZED (
    SELECT c.oid,c.relowner,c.relacl FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname!~'^pg_' AND n.nspname<>'information_schema' AND c.relkind IN ('r','p','v','m','f','S')
  ), grants AS (
    SELECT r.oid,g.grantee,g.privilege_type,g.is_grantable,NULL::text AS column_name
    FROM relations r CROSS JOIN LATERAL aclexplode(r.relacl) g
    UNION ALL
    SELECT r.oid,g.grantee,g.privilege_type,g.is_grantable,a.attname::text
    FROM relations r JOIN pg_attribute a ON a.attrelid=r.oid AND a.attnum>0 AND NOT a.attisdropped
    CROSS JOIN LATERAL aclexplode(a.attacl) g
  ), operations AS (
    SELECT op::regprocedure::oid AS oid FROM unnest(ARRAY[
      'ixway_scope.bind(text,uuid,uuid,uuid,uuid,bigint,bigint,bigint,text,bigint)','ixway_scope.inference_lineage()'] ||
      (CASE WHEN writing THEN ARRAY['ixway_scope.current_work_scope()','ixway_scope.current_settlement_scope()',
        'ixway_scope.admit_inference(uuid,uuid,uuid,uuid,bigint,integer,integer,bigint)','ixway_scope.fence_inference()',
        'ixway_scope.fence_inference_tenant()','ixway_scope.acknowledge_inference_receipts(jsonb)']
       ELSE ARRAY['ixway_scope.current_tenant()','ixway_scope.inference_snapshot(integer)',
        'ixway_scope.pending_inference_receipts()','ixway_scope.unsettled_inference(uuid)','ixway_scope.witness_inference(uuid,uuid)',
        'ixway_scope.inference_fence_member(uuid,uuid,uuid,uuid,bigint,bigint)','ixway_scope.inference_boot_member(uuid,uuid,uuid,uuid,bigint,bigint)']
       END)) op
  )
  SELECT current_user=session_user
    AND EXISTS (SELECT FROM pg_roles r WHERE r.rolname=current_user
      AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication)
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member=r.oid))
    AND (NOT writing OR (current_setting('fsync')='on' AND current_setting('full_page_writes')='on' AND NOT pg_is_in_recovery()))
    AND NOT has_database_privilege(current_user,current_database(),'CREATE')
    AND NOT EXISTS (SELECT FROM pg_database WHERE datname=current_database() AND datdba=current_user::regrole)
    AND has_schema_privilege(current_user,'public','USAGE') AND has_schema_privilege(current_user,'ixway_scope','USAGE')
    AND NOT EXISTS (SELECT FROM pg_namespace n WHERE n.nspname!~'^pg_' AND n.nspname<>'information_schema'
      AND has_schema_privilege(current_user,n.oid,'CREATE'))
    AND NOT EXISTS (SELECT FROM relations WHERE relowner=current_user::regrole)
    AND NOT EXISTS (SELECT FROM unnest(ARRAY['public.projects','public.virtual_keys','public.usage_receipts',
      'public.tenant_dispatch_claims','public.gateway_requests','public.users','public.account_access_grants',
      'public.applications','public.external_identities','public.managed_authority_principals','public.managed_owner_grants',
      'ixway_scope.inference_organizations','ixway_scope.inference_eras','ixway_scope.inference_routes','ixway_scope.inference_reservations',
      'ixway_scope.inference_accounts','ixway_scope.inference_tenant_fences','ixway_scope.inference_boot_controls',
      'ixway_scope.inference_boot_fences','ixway_scope.inference_fences']) t
      JOIN pg_class c ON c.oid=t::regclass WHERE NOT (c.relforcerowsecurity AND row_security_active(c.oid)))
    AND NOT EXISTS (SELECT FROM allowed a WHERE a.role_writes=writing AND
      CASE WHEN a.columns IS NULL THEN NOT has_table_privilege(current_user,a.relation,a.operation)
      ELSE EXISTS (SELECT FROM unnest(a.columns) col WHERE NOT has_column_privilege(current_user,a.relation,col,a.operation)) END)
    AND NOT EXISTS (SELECT FROM grants g WHERE g.grantee IN (0,current_user::regrole)
      AND (g.grantee=0 OR g.is_grantable OR NOT EXISTS (SELECT FROM allowed a
        WHERE (a.role_writes,a.relation,a.operation)=(writing,g.oid,g.privilege_type)
          AND (a.columns IS NULL OR g.column_name=ANY(a.columns)))))
    AND NOT EXISTS (SELECT FROM operations WHERE NOT has_function_privilege(current_user,oid,'EXECUTE'))
    AND NOT EXISTS (SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
      WHERE n.nspname!~'^pg_' AND n.nspname<>'information_schema' AND p.prosecdef
        AND has_function_privilege(current_user,p.oid,'EXECUTE')
        AND (NOT EXISTS (SELECT FROM operations WHERE oid=p.oid)
          OR has_function_privilege(current_user,p.oid,'EXECUTE WITH GRANT OPTION')
          OR EXISTS (SELECT FROM aclexplode(COALESCE(p.proacl,acldefault('f',p.proowner))) g WHERE g.grantee=0)))
$$;
-- statement
REVOKE ALL ON FUNCTION ixway_scope.inference_role_ready(boolean) FROM PUBLIC;
