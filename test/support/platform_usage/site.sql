-- Only the disposable database from compose.yml. CE has no Sites API.
WITH team AS (
  INSERT INTO teams (name, inserted_at, updated_at, setup_complete)
  SELECT 'Ixway synthetic qualification', now(), now(), true
  WHERE NOT EXISTS (SELECT 1 FROM sites WHERE domain = 'ixway-ui')
  RETURNING id
)
INSERT INTO sites (domain, timezone, inserted_at, updated_at, team_id, allowed_event_props)
SELECT 'ixway-ui', 'Etc/UTC', now(), now(), id,
       ARRAY['feature', 'outcome', 'duration_bucket']
FROM team
ON CONFLICT (domain) DO NOTHING;
