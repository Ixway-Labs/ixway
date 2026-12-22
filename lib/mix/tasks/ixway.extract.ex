defmodule Mix.Tasks.Ixway.Extract do
  @shortdoc "Enqueues turn-insight labeling over the extraction-eligible turns"

  @moduledoc """
  The labeling backfill (ADR-0030), opt-in by invocation —
  ADR-0028's posture: extraction spends tokens, so it runs when invoked and
  never otherwise.

      mix ixway.extract [--limit N] [--dry-run]
      mix ixway.extract --sessions [--limit N] [--dry-run]
      mix ixway.extract --relink-outputs

  Enqueues one job per extraction-eligible turn — and one per
  threshold-crossing tool call (the sampled tier: each session's top-N
  calls by attributed tokens, errored calls, operator-listed tools) — on the
  `:extract` queue (single-slot — one in-flight labeling call). The worker
  rebuilds each digest and skips any already labeled, so re-running this
  over an unchanged plane costs zero backend calls; only changed turns and
  calls — new traffic, edited detectors, a redaction pass — reach the model.

  ## Backend

  Configured under `config :ixway, Ixway.Observe.Extract` — see the
  documented block in `config/runtime.exs` (`IXWAY_EXTRACT_BACKEND` and
  friends). Unconfigured or half-configured means extraction is off and
  this task says so. HTTP backends are probed first: an unreachable engine
  leaves the queue empty rather than full of jobs that can only snooze —
  the "local-first, probe-gated, silently off" posture, made audible here
  because the operator explicitly invoked the task.

  ## Options

    * `--limit` - enqueue at most N turns and N calls (oldest ids first,
      deterministic)
    * `--dry-run` - report the eligible counts without enqueuing
    * `--sessions` - run the **session tier** instead (ADR-0034): one job per
      settled conversational session. Its own opt-in
      (`IXWAY_EXTRACT_SESSIONS`) on top of the backend, because it sends turn
      summaries and each session's opening line — a second consent decision
      under ADR-0031, not something a configured backend implies.
    * `--relink-outputs` - point every existing work product at its durable
      output (`work_products.output_id`, ADR-0067) without labeling anything:
      no backend, no queue, no consent question — one read and one write per
      turn, in this process. The repair path for a plane labeled before the
      link existed; the labeler links every turn it labels from now on.

  ## The session tier

  A session is labeled once it has stopped producing content — a live one has
  no settled answer to "what was this for". Live sessions are held back and
  said so, never silently skipped. The memo is the session's content hash, so
  a plane whose sessions have not changed costs zero backend calls, and the
  dry run prints both numbers because the gap between them is the whole
  economic argument.

  """

  use Mix.Task

  alias Ixway.Observe.Extract
  alias Ixway.Observe.Outputs.Link

  @requirements ["app.start"]

  @switches [limit: :integer, dry_run: :boolean, sessions: :boolean, relink_outputs: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    if opts[:relink_outputs], do: relink_outputs(), else: label(opts)
  end

  # Deliberately before the backend gate: linking reads two tables the
  # plane already holds and sends nothing anywhere.
  defp relink_outputs do
    report = Link.relink()

    Mix.shell().info(
      "#{report.products} linkable work product(s) over their turns' outputs: " <>
        "#{report.linked} link(s) written, #{report.titled} output(s) titled"
    )
  end

  defp label(opts) do
    with :configured <- configured(),
         :ok <- session_tier(opts),
         :ok <- probe() do
      report(opts)
    else
      :off ->
        Mix.shell().info(
          "extraction is off — configure a backend (IXWAY_EXTRACT_BACKEND; " <>
            "see config/runtime.exs) to label turns"
        )

      :session_tier_off ->
        Mix.shell().info(
          "the session tier is off — set IXWAY_EXTRACT_SESSIONS=true to summarize " <>
            "sessions. It sends turn summaries and each session's opening line, so it " <>
            "is its own opt-in rather than something a configured backend implies."
        )

      {:error, reason} ->
        Mix.shell().info(
          "extraction backend unreachable (#{inspect(reason)}) — staying off; " <>
            "nothing enqueued"
        )
    end
  end

  defp report(opts) do
    cond do
      opts[:sessions] && opts[:dry_run] -> Mix.shell().info(session_dry_run())
      opts[:sessions] -> Mix.shell().info(enqueue_sessions(opts[:limit]))
      opts[:dry_run] -> Mix.shell().info(turn_dry_run())
      true -> Mix.shell().info(enqueue_turns(opts[:limit]))
    end
  end

  defp turn_dry_run do
    "#{Extract.eligible_count()} extraction-eligible turn(s); " <>
      "#{Extract.selected_call_count()} threshold-crossing call(s)"
  end

  defp enqueue_turns(limit) do
    turns = Extract.backfill(limit)
    calls = Extract.backfill_calls(limit)
    "enqueued #{turns} turn(s) and #{calls} call(s) on the :extract queue"
  end

  # Both numbers, because the gap is the point: most of a settled plane
  # memo-hits and costs nothing.
  defp session_dry_run do
    settled = Extract.settled_session_count()
    unlabeled = Extract.unlabeled_session_digest_count()

    "#{settled} settled session(s) eligible; #{unlabeled} distinct digest(s) unlabeled " <>
      "(#{settled - unlabeled} will memo-hit an existing label at zero backend calls)"
  end

  defp enqueue_sessions(limit) do
    "enqueued #{Extract.backfill_sessions(limit)} session(s) on the :extract queue"
  end

  # `&&`, not `and`: an absent switch is `nil` rather than `false`, and `and`
  # demands a boolean on its left — so this raised `BadBooleanError` on every
  # invocation *without* `--sessions`, which is to say on the whole turn and
  # call backfill path.
  defp session_tier(opts) do
    if opts[:sessions] && not Extract.session_tier?(), do: :session_tier_off, else: :ok
  end

  defp configured do
    case Extract.configured_backend() do
      {:ok, _backend} -> :configured
      :off -> :off
    end
  end

  defp probe, do: Extract.probe()
end
