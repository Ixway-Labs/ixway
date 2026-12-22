defmodule Mix.Tasks.Ixway.Rollups.Rebuild do
  @shortdoc "Re-derives the observe rollup tables from raw ledger rows"

  @moduledoc """
  Re-derives `ledger_rollups` and `spend_rollups` from `gateway_requests` and
  clears `budget_spend_rollups` (the budget re-warm re-seeds those lazily, one
  point read plus one raw SUM per {key, window}).

  The rollups are maintained incrementally by the ledger writer; this task is
  drift repair — for a bucket lost to an isolated side-effect failure (the
  writer logs and counts those), or after restoring a database from backup.
  It replays history in one pass, so on a very large ledger expect it to take
  as long as one full-table aggregate.

  Run it once after upgrading to a release that adds a rollup counter. The
  `refused` counter (policy refusals, a subset of `errors`) is one: buckets
  written before it existed read zero refusals until this runs, so Overview
  counts their refusals as "not ok" and `mix ixway.audit`'s rollup
  conservation check reports the gap. The Input columns
  (`total_input_tokens`, `uncached_input_tokens`, `cache_write_tokens`) are
  another: buckets written before them are empty, so Overview, Spend and
  People show `—` for Input over any window that includes them until this
  runs. The running server offers the same repair as Settings → Instance →
  Operations → Rebuild rollups.

      mix ixway.rollups.rebuild
  """

  use Mix.Task

  alias Ixway.Observe.{Rollups, Spend}

  @requirements ["app.start"]

  @impl Mix.Task
  def run(_args) do
    :ok = Rollups.rebuild()
    :ok = Spend.rebuild()
    Mix.shell().info("rollups rebuilt from raw ledger rows")
  end
end
