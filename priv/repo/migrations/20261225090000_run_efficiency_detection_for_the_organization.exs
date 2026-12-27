defmodule Ixway.Repo.Migrations.RunEfficiencyDetectionForTheOrganization do
  @moduledoc """
  Recurring detection stops borrowing a person's authority (ADR-0305).

  `custodian_id` becomes optional and unused, and removing that account no
  longer deletes the project's schedule and scan history. `enabled` becomes a
  choice: NULL follows the organization's `efficiency.detection` setting.

  New installations analyze every project. An existing one is saved as
  `selected`, so an upgrade starts no analysis of anybody's traffic that was
  not already running. A schedule stays on only when it was still being scanned,
  its custodian may still configure the project and read its people, and no
  stored display setting forbade the scans. Any other returns to "nobody chose".
  An idle project was still scanned hourly, so its last scan is compared with
  the newest request anywhere. Settings given by the environment are not visible
  here; scans they stopped are recognized by that comparison alone.
  """
  use Ecto.Migration

  def up do
    drop constraint(:efficiency_schedules, :efficiency_schedules_custodian_id_fkey)

    alter table(:efficiency_schedules) do
      modify :custodian_id, references(:users, type: :binary_id, on_delete: :nilify_all),
        null: true

      modify :enabled, :boolean, null: true, default: nil
    end

    execute("""
    UPDATE efficiency_schedules s
       SET enabled = NULL, revision = s.revision + 1
     WHERE s.enabled
       AND (
         coalesce(greatest(s.last_incremental_end, s.last_refresh_at), s.updated_at)
           + interval '2 days' < (SELECT max(requested_at) FROM gateway_requests)
         OR NOT EXISTS (
           SELECT 1 FROM users u
            WHERE u.id = s.custodian_id AND u.status = 'active'
              AND ((u.role IN ('owner', 'operator') AND u.people_read)
                OR EXISTS (
                  SELECT 1 FROM account_access_grants g
                   WHERE g.user_id = u.id AND g.project_id = s.project_id
                     AND g.role = 'project_admin' AND g.people_read
                     AND (g.expires_at IS NULL OR g.expires_at > now())
                ))
         )
         OR EXISTS (
           SELECT 1 FROM operator_settings o
            WHERE (o.key IN ('insights.individual_level', 'query.enabled')
                   AND o.value -> 'value' = 'false'::jsonb)
               OR (o.key = 'insights.min_group_size' AND o.value -> 'value' <> '1'::jsonb)
         )
       )
    """)

    execute("""
    INSERT INTO operator_settings (key, value, inserted_at, updated_at)
    SELECT 'efficiency.detection', jsonb_build_object('value', 'selected'), now(), now()
    WHERE EXISTS (SELECT 1 FROM users)
       OR EXISTS (SELECT 1 FROM virtual_keys)
       OR EXISTS (SELECT 1 FROM operator_settings)
       OR EXISTS (SELECT 1 FROM gateway_requests)
    ON CONFLICT (key) DO NOTHING
    """)
  end

  # The setting stays: an earlier release ignores it, and a second upgrade must
  # not widen what the operator chose. A schedule nobody holds cannot run there.
  def down do
    execute("DELETE FROM efficiency_schedules WHERE custodian_id IS NULL")
    execute("UPDATE efficiency_schedules SET enabled = false WHERE enabled IS NULL")
    drop constraint(:efficiency_schedules, :efficiency_schedules_custodian_id_fkey)

    alter table(:efficiency_schedules) do
      modify :custodian_id, references(:users, type: :binary_id, on_delete: :delete_all),
        null: false

      modify :enabled, :boolean, null: false, default: false
    end
  end
end
