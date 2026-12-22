defmodule Ixway.Observe.RetentionSweep do
  @moduledoc """
  The scheduled half of `Ixway.Observe.Retention`.

  Retention was implemented, tested, and never called — the policy existed and
  nothing enforced it, which is the failure mode that looks like working code
  right up until a disk fills. This worker is the enforcement, run daily by
  `Oban.Plugins.Cron`.

  Each window is independently configurable and independently skippable, and a
  nil window means "do not sweep" rather than "sweep everything" — the
  direction a misread config should fail in when the operation is a delete.
  That matters most for `ledger_days`: the ledger is billing history, so the
  shipped default is nil (keep forever) and pruning it is an explicit opt-in.

  One deadline is built per run and threaded through every sweep, so the
  configured time budget bounds the whole job rather than each table. A run
  that hits the budget stops cleanly mid-table and the next daily
  run continues — retention on a large ledger is amortized, never a single
  statement that outgrows its timeout and then fails identically forever.

  The sweeps run biggest-reclaim-first: raw captures, forgotten content, the
  superseded labels that describe it, then the ledger prune — and
  `sweep_unreferenced` last, because the blocks it can reclaim are exactly
  the ones the same run's ledger prune just released.
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  require Logger

  alias Ixway.Observe.{CapturePartitions, Retention}
  alias Ixway.Operator.Settings

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    now = DateTime.utc_now()
    opts = [deadline: Retention.deadline(time_budget_ms: args["time_budget_ms"])]

    # The week of capture partitions ahead (ADR-0146). Before the purge, so a
    # day that landed in the default partition is moved out and can be
    # dropped whole when its time comes.
    CapturePartitions.ensure()
    receipts = Retention.prune_usage_receipts(opts)

    purged = sweep(:raw_capture_days, args, now, &Retention.purge_raw_captures(&1, opts))
    forgotten = sweep(:forget_content_days, args, now, &Retention.forget_content(&1, opts))
    # Superseded labels inherit the tier of the content they describe
    # (ADR-0035), so they ride the *content* window rather than gaining one:
    # no new knob, no new policy vocabulary, and a deployment that keeps
    # content forever keeps its labels forever, which is the answer it
    # already gave.
    superseded =
      sweep(:forget_content_days, args, now, &Retention.sweep_superseded_insights(&1, opts))

    pruned = sweep(:ledger_days, args, now, &Retention.prune_ledger(&1, opts))
    app_content = Ixway.Execution.Retention.purge_expired(now, opts)
    swept = Retention.sweep_unreferenced(opts)
    # After both paths that delete captures: the purge above and the
    # ledger prune's cascade (ADR-0144).
    chunks = Retention.sweep_capture_chunks(opts)

    if receipts + purged + forgotten + superseded + pruned + app_content + swept + chunks > 0 do
      Logger.info(
        "retention sweep: #{receipts} acknowledged receipt(s) pruned, #{purged} raw capture(s) purged, " <>
          "#{forgotten} block(s) forgotten, #{superseded} superseded label(s) collected, " <>
          "#{pruned} ledger row(s) pruned, #{app_content} application payload(s) purged, " <>
          "#{swept} unreferenced block(s) deleted, #{chunks} capture chunk(s) collected"
      )
    end

    :telemetry.execute(
      [:ixway, :observe, :retention_sweep],
      %{
        receipts: receipts,
        purged: purged,
        forgotten: forgotten,
        superseded: superseded,
        pruned: pruned,
        app_content: app_content,
        swept: swept,
        capture_chunks: chunks
      },
      %{}
    )

    :ok
  end

  # Job args override config so an operator can run a one-off window by hand
  # without editing config and restarting.
  defp sweep(key, args, now, fun) do
    case window(key, args) do
      nil -> 0
      days -> fun.(DateTime.add(now, -days * 24 * 60 * 60, :second))
    end
  end

  defp window(key, args) do
    case Map.get(args, Atom.to_string(key), :unset) do
      :unset -> Settings.value!("retention.#{key}")
      value -> value
    end
  end
end
