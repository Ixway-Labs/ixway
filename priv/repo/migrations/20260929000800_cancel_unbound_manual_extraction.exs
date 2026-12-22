defmodule Ixway.Repo.Migrations.CancelUnboundManualExtraction do
  use Ecto.Migration

  def up do
    # These legacy jobs do not distinguish automatic deployment work from a
    # manual coordinator's descendants. Their caller cannot be recovered from
    # turn/call/session IDs. Under coordinated maintenance, cancel unbound
    # outstanding jobs and let configured automatic schedulers or authorized
    # operators reenqueue work with explicit current authority.
    execute """
    UPDATE oban_jobs SET state = 'cancelled', cancelled_at = now()
    WHERE worker = 'Ixway.Observe.Extract.Worker'
      AND state IN ('available', 'scheduled', 'retryable', 'executing')
      AND NOT COALESCE(
        jsonb_typeof(args->'authority') = 'object'
        AND args->'authority'->>'authority_actor_type' IN ('human', 'service', 'system'), false
      )
    """
  end

  def down do
    raise Ecto.MigrationError,
          "Cannot downgrade extraction authority or restore jobs with unverifiable initiators. " <>
            "Use forward repair or restore a premigration backup under coordinated maintenance."
  end
end
