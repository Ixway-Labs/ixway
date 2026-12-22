-- Install as a dedicated owner in one transaction. Serving logins receive
-- schema USAGE and EXECUTE only on bind and current_tenant.
CREATE SCHEMA ixway_scope;
-- statement
CREATE TABLE ixway_scope.assignments (
  id uuid PRIMARY KEY,
  cell_id uuid NOT NULL,
  boot_id uuid NOT NULL,
  tenant_id uuid NOT NULL,
  storage_era bigint NOT NULL CHECK (storage_era > 0),
  authority_epoch bigint NOT NULL CHECK (authority_epoch >= 0),
  generation bigint NOT NULL CHECK (generation > 0),
  active boolean NOT NULL DEFAULT true
);
-- statement
CREATE TABLE ixway_scope.bindings (
  digest bytea PRIMARY KEY,
  ticket_id text UNIQUE NOT NULL DEFAULT gen_random_uuid()::text,
  ticket_secret uuid NOT NULL DEFAULT gen_random_uuid(),
  cell_id uuid NOT NULL,
  boot_id uuid NOT NULL,
  assignment_id uuid NOT NULL REFERENCES ixway_scope.assignments(id),
  tenant_id uuid NOT NULL,
  storage_era bigint NOT NULL,
  authority_epoch bigint NOT NULL,
  generation bigint NOT NULL,
  purpose text NOT NULL,
  expires_at bigint NOT NULL,
  principal name NOT NULL,
  can_write boolean NOT NULL,
  revoked boolean NOT NULL DEFAULT false
);
-- statement
CREATE VIEW ixway_scope.current_bindings AS
SELECT b.* FROM ixway_scope.bindings b
JOIN ixway_scope.assignments a ON
  (a.id, a.cell_id, a.boot_id, a.tenant_id, a.storage_era, a.authority_epoch, a.generation) =
  (b.assignment_id, b.cell_id, b.boot_id, b.tenant_id, b.storage_era, b.authority_epoch, b.generation)
WHERE a.active AND NOT b.revoked;
-- statement
-- The signed setting is valid only while this backend owns the same virtual
-- transaction. Readers get that identity without allocating a permanent XID.
CREATE FUNCTION ixway_scope.transaction_ticket(ticket_id text, secret uuid) RETURNS text
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT ticket_id || ':' || encode(sha256(uuid_send(secret)
      || int4send(pg_backend_pid())
      || timestamptz_send(pg_postmaster_start_time())
      || timestamptz_send(transaction_timestamp())
      || convert_to(virtualtransaction, 'UTF8')), 'hex')
  FROM pg_locks
  WHERE pid = pg_backend_pid() AND locktype = 'virtualxid'
    AND mode = 'ExclusiveLock' AND granted AND virtualxid = virtualtransaction
$$;
-- statement
CREATE FUNCTION ixway_scope.bind(
  token text, cell uuid, boot uuid, assignment uuid, tenant uuid,
  era bigint, epoch bigint, placement bigint, intended_purpose text, expiry bigint
) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  binding ixway_scope.current_bindings%ROWTYPE;
  ticket text;
  writing boolean := current_setting('transaction_read_only') = 'off';
BEGIN
  IF octet_length(token) <> 64 OR NOT EXISTS (
    SELECT FROM pg_roles
    WHERE rolname = session_user
      AND NOT (rolsuper OR rolbypassrls OR rolcreaterole OR rolcreatedb OR rolreplication)
      AND NOT EXISTS (SELECT FROM pg_auth_members WHERE member = pg_roles.oid)
  ) THEN
    RETURN false;
  END IF;

  -- Lock the binding and its current assignment until accepted writes commit.
  -- A read-only transaction verifies both without taking a row lock.
  IF writing THEN
    SELECT current_bindings.* INTO binding
    FROM ixway_scope.current_bindings
    WHERE digest = sha256(convert_to(token, 'UTF8'))
      AND cell_id = cell AND boot_id = boot AND assignment_id = assignment
      AND tenant_id = tenant AND storage_era = era AND authority_epoch = epoch
      AND generation = placement AND purpose = intended_purpose
      AND can_write = writing AND principal = session_user
      AND expires_at = expiry AND expires_at > extract(epoch FROM statement_timestamp())
      FOR SHARE OF current_bindings;
  ELSE
    SELECT current_bindings.* INTO binding
    FROM ixway_scope.current_bindings
    WHERE digest = sha256(convert_to(token, 'UTF8'))
      AND cell_id = cell AND boot_id = boot AND assignment_id = assignment
      AND tenant_id = tenant AND storage_era = era AND authority_epoch = epoch
      AND generation = placement AND purpose = intended_purpose
      AND can_write = writing AND principal = session_user
      AND expires_at = expiry AND expires_at > extract(epoch FROM statement_timestamp())
      ;
  END IF;

  IF binding.ticket_id IS NULL THEN
    RETURN false;
  END IF;

  ticket := ixway_scope.transaction_ticket(binding.ticket_id, binding.ticket_secret);

  IF ticket IS NULL THEN
    RETURN false;
  END IF;

  PERFORM set_config('ixway_scope.ticket', ticket, true);
  RETURN true;
END
$$;
-- statement
CREATE FUNCTION ixway_scope.current_tenant() RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT tenant_id FROM ixway_scope.current_bindings
  WHERE ticket_id = left(current_setting('ixway_scope.ticket', true), 36)
    AND current_setting('ixway_scope.ticket', true) =
        ixway_scope.transaction_ticket(ticket_id, ticket_secret)
    AND principal = session_user
    AND can_write = (current_setting('transaction_read_only') = 'off')
    AND expires_at > extract(epoch FROM statement_timestamp())
$$;
-- statement
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ixway_scope FROM PUBLIC;
-- statement
REVOKE ALL ON ALL TABLES IN SCHEMA ixway_scope FROM PUBLIC;
-- statement
REVOKE ALL ON SCHEMA ixway_scope FROM PUBLIC;
