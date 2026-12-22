defmodule Ixway.Repo.Migrations.ScopeActiveEfficiencyScansByType do
  @moduledoc """
  A schedule runs one active scan per finding type and mode. Scans recorded
  before multiple types carry no `type_id` option and belong to replay.
  """
  use Ecto.Migration

  @replay "ixway.tool_result_replay"

  def up do
    drop index(:efficiency_scans, [:schedule_id, :mode], name: :efficiency_active_scheduled_scan)

    execute("""
    CREATE UNIQUE INDEX efficiency_active_scheduled_scan ON efficiency_scans
      (schedule_id, mode, (coalesce(options->>'type_id', '#{@replay}')))
      WHERE schedule_id IS NOT NULL AND status IN ('pending', 'running')
    """)
  end

  def down do
    # The narrower index admits only replay's active scans; stop the others.
    execute("""
    UPDATE efficiency_scans
       SET status = 'blocked', last_error = 'schedule_changed', updated_at = now()
     WHERE schedule_id IS NOT NULL AND status IN ('pending', 'running')
       AND coalesce(options->>'type_id', '#{@replay}') <> '#{@replay}'
    """)

    execute("DROP INDEX efficiency_active_scheduled_scan")

    create unique_index(:efficiency_scans, [:schedule_id, :mode],
             where: "schedule_id IS NOT NULL AND status IN ('pending', 'running')",
             name: :efficiency_active_scheduled_scan
           )
  end
end
