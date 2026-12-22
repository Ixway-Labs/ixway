defmodule Ixway.Repo.Migrations.SnapshotReportingIdentityProjects do
  @moduledoc """
  Preserve occurrence project custody in identity rollups and live folds.

  Legacy buckets acquire a project only when the retained occurrences exactly
  match their count and unanimously name one known project. Incomplete or mixed
  custody stays unknown. This changes derived identity metadata, retaining every
  financial counter and amount; ledger rows and hashes are untouched.
  """
  use Ecto.Migration

  def up do
    execute """
    CREATE FUNCTION ixway_reporting_identity(project uuid, key uuid, account text, asserted text, application text)
    RETURNS text LANGUAGE sql IMMUTABLE AS $$
      SELECT CASE WHEN COALESCE(key::text, '') = '' AND COALESCE(account, '') = ''
                       AND COALESCE(asserted, '') = '' AND COALESCE(application, '') = ''
                  THEN '|||'
                  ELSE 'v2:' || COALESCE(project::text, 'unknown') || '|' ||
                       COALESCE(key::text, '') || '|' || COALESCE(account, '') || '|' ||
                       COALESCE(asserted, '') || '|' || COALESCE(application, '') END
    $$
    """

    execute "LOCK TABLE spend_rollups IN ACCESS EXCLUSIVE MODE"

    execute """
    WITH proof AS MATERIALIZED (
      SELECT date_trunc('hour', requested_at) AS bucket,
             COALESCE(virtual_key_id::text, '') || '|' || COALESCE(account_uuid, '') || '|' ||
               COALESCE(asserted_user, '') || '|' || COALESCE(application_name, '') AS identity,
             COUNT(*) AS occurrences, COUNT(project_id) AS known_occurrences,
             COUNT(DISTINCT project_id) AS projects, MIN(project_id::text) AS project
      FROM gateway_requests
      GROUP BY 1, 2
    ), qualified AS (
      SELECT s.bucket_start, s.dimension_value,
             CASE WHEN p.occurrences = s.requests AND p.known_occurrences = p.occurrences
                        AND p.projects = 1 THEN p.project ELSE 'unknown' END AS project
      FROM spend_rollups s LEFT JOIN proof p
        ON p.bucket = s.bucket_start AND p.identity = s.dimension_value
      WHERE s.dimension = 'identity' AND s.dimension_value <> '|||'
        AND s.dimension_value NOT LIKE 'v2:%'
    )
    UPDATE spend_rollups s SET dimension_value = 'v2:' || q.project || '|' || s.dimension_value
    FROM qualified q WHERE s.dimension = 'identity' AND s.bucket_start = q.bucket_start
      AND s.dimension_value = q.dimension_value
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade reporting project snapshots. " <>
            "Use forward repair or restore the premigration database and required encryption keys."
  end
end
