CREATE SCHEMA tenant_fixture
-- statement
CREATE TABLE tenant_fixture.projects (
  tenant_id uuid NOT NULL,
  id uuid NOT NULL,
  label text NOT NULL,
  PRIMARY KEY (tenant_id, id)
)
-- statement
CREATE TABLE tenant_fixture.events (
  tenant_id uuid NOT NULL,
  project_id uuid NOT NULL,
  event_date date NOT NULL,
  FOREIGN KEY (tenant_id, project_id) REFERENCES tenant_fixture.projects (tenant_id, id)
) PARTITION BY RANGE (event_date)
-- statement
CREATE TABLE tenant_fixture.events_current PARTITION OF tenant_fixture.events
  FOR VALUES FROM ('2026-01-01') TO ('2027-01-01')
-- statement
CREATE TABLE tenant_fixture.events_default PARTITION OF tenant_fixture.events DEFAULT
-- statement
ALTER TABLE tenant_fixture.projects ENABLE ROW LEVEL SECURITY
-- statement
ALTER TABLE tenant_fixture.projects FORCE ROW LEVEL SECURITY
-- statement
ALTER TABLE tenant_fixture.events ENABLE ROW LEVEL SECURITY
-- statement
ALTER TABLE tenant_fixture.events FORCE ROW LEVEL SECURITY
-- statement
CREATE POLICY tenant_scope ON tenant_fixture.projects
  USING (tenant_id = (SELECT ixway_scope.current_tenant()))
  WITH CHECK (tenant_id = (SELECT ixway_scope.current_tenant()))
-- statement
CREATE POLICY tenant_scope ON tenant_fixture.events
  USING (tenant_id = (SELECT ixway_scope.current_tenant()))
  WITH CHECK (tenant_id = (SELECT ixway_scope.current_tenant()))
-- statement
CREATE VIEW tenant_fixture.project_report WITH (security_invoker = true)
  AS SELECT id, label FROM tenant_fixture.projects
