defmodule Ixway.Observe.Pipeline do
  @moduledoc """
  The observation plane's ingest pipeline (requests flow through plain
  supervised processes; observations flow through Broadway).

  It replaces the original `Observe.Buffer` **behind the same telemetry seam** —
  `Ixway.Observe.emit/1` and `Ixway.Observe.Envelope` are untouched, and the
  parity suite asserts the ledger row is identical to what the buffer wrote.

  ## Why the topology looks like this

      producer (1)        envelopes arrive by cast from the request path
        ↓
      processors (N)      Settlement.prepare/1 — SSE parsing, usage
        ↓                 normalization, pricing, counterfactual
      batcher (1)         Writer.commit/1 — chain hash, insert, side effects

  The tamper-evident hash chain forces a single writer per `chain_id`, so the naive
  reading is that ingest cannot be parallelized at all. But only the chain
  stamp and the insert actually need serializing. Parsing a 400 KB SSE body
  and resolving a price are per-request work that the original buffer did
  serially only because it happened to live in the same process.

  Splitting them is the whole point: the expensive half now runs `N` wide, and
  the batcher amortizes the process hop and the database checkout across a
  batch while still inserting row-by-row (see `Ixway.Observe.Writer` for why
  `insert_all` over a batch would break the chain).

  ## Failure

  A message that raises in a processor is logged, counted, and dropped — one
  poison envelope must not stall the pipeline behind it. `handle_failed/2`
  advances the settled counter, because a failure that skips it turns
  `Ixway.Observe.sync/0` into a hang.
  """

  use Broadway

  require Logger

  alias Broadway.Message
  alias Ixway.Metrics.SettlementPerformance
  alias Ixway.Observe.{Pipeline, Settlement, Writer}
  alias Ixway.Operator.Settings

  # How long each stage gets to finish its in-flight messages when the node
  # stops. Broadway's default is 30s per stage, which alone outlasts a
  # Kubernetes termination grace. `Ixway.Drain` has already flushed through
  # here with `Ixway.Observe.sync/1` while the endpoint was still up, so what
  # is left is what settled after that — normally nothing, and a batch or two
  # at most. A commit still retrying an unreachable Postgres when this runs
  # out is lost, as it would have been after its retries (ADR-0176).
  @shutdown_ms 5_000

  @doc false
  @spec start_link(opts :: keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(opts) do
    Broadway.start_link(__MODULE__,
      name: __MODULE__,
      producer: [
        module: {Pipeline.Producer, opts},
        transformer: {Pipeline.Producer, :transform, []},
        concurrency: 1
      ],
      processors: [default: [concurrency: processor_concurrency()]],
      # Pinned to one: the chain has exactly one writer per chain_id. The
      # batch size trades ingest latency for fewer database checkouts; the
      # timeout bounds how long a lone request waits to be recorded, which the
      # live tail is watching.
      batchers: [
        default: [concurrency: 1, batch_size: batch_size(), batch_timeout: batch_timeout()]
      ],
      shutdown: @shutdown_ms
    )
  end

  @impl true
  def handle_message(:default, %Message{data: envelope} = message, _context) do
    settlement = Settlement.prepare(envelope)
    SettlementPerformance.record(settlement)

    Message.update_data(message, fn _data -> settlement end)
    |> Message.put_batcher(:default)
  end

  # How long a batch is held for Postgres to come back before its rows are
  # dropped (loudly). Short blips settle with zero loss; a real outage
  # degrades to counted drops while the proxy keeps serving — never a crash,
  # never unbounded memory (the producer's queue is bounded).
  @commit_attempts 15
  @pool_busy_backoff_ms 250

  @impl true
  def handle_batch(:default, messages, _batch_info, _context) do
    messages |> Enum.map(& &1.data) |> commit_with_retry(1)
    messages
  end

  defp commit_with_retry(settlements, attempt) do
    # A caller timeout cannot cancel the Writer's durable work. Keep this
    # batch owned until its reply so a late commit cannot also be counted as
    # failed by Broadway. Observer sync retains its separate bounded deadline.
    case Writer.commit(settlements, :infinity) do
      :ok ->
        :ok

      {:error, :pool_busy} ->
        # Postgres is up and this node's pool is saturated. Waiting spends no
        # outage attempt: the batcher blocking is the backpressure, and the
        # producer's bounded queue and Admission's observe-backlog shed govern
        # what happens upstream. Dropping here lost billable rows while the
        # database answered.
        Process.sleep(@pool_busy_backoff_ms)
        commit_with_retry(settlements, attempt)

      {:error, :db_unavailable} when attempt < @commit_attempts ->
        # Blocking this batcher is the point: Broadway stops demanding, so
        # overflow accumulates in the producer's bounded queue where the
        # degrade/drop policy governs loss. Re-commit of a partially persisted
        # batch is idempotent.
        Process.sleep(min(200 * attempt, 5_000))
        commit_with_retry(settlements, attempt + 1)

      {:error, :db_unavailable} ->
        count = length(settlements)

        Logger.error(
          "observe batch dropped after #{@commit_attempts} attempts: Postgres unreachable " <>
            "(#{count} settlements lost)"
        )

        :telemetry.execute(
          [:ixway, :observe, :envelope_dropped],
          %{count: count},
          %{
            reason: :db_unavailable
          }
        )

        Writer.failed(count)
    end
  end

  @impl true
  def handle_failed(messages, _context) do
    count = length(messages)

    Enum.each(messages, fn %Message{status: status} ->
      Logger.error("observe pipeline dropped an envelope: #{describe_failure(status)}")
    end)

    :telemetry.execute([:ixway, :observe, :envelope_dropped], %{count: count}, %{
      reason: :processor_failure
    })

    # Failures still have to move the counter, or a sync waits forever for
    # rows that are never coming.
    Writer.failed(count)

    messages
  end

  # Never `inspect/1` the raw status. A Broadway failure carries the
  # stacktrace, and a stacktrace entry captured with its arguments can contain
  # the `%Envelope{}` — whose `request_headers` still hold the caller's
  # verbatim `authorization` and `x-api-key`, because scrubbing happens later
  # in `Writer.scrub_headers/1`. Inspecting it writes live credentials to the
  # log at error level.
  defp describe_failure({:failed, reason}), do: "failed: #{safe(reason)}"

  defp describe_failure({:error, kind, reason, stacktrace}) do
    "#{kind}: #{safe(reason)} at #{top_frame(stacktrace)}"
  end

  defp describe_failure(other), do: safe(other)

  # Arity only, never arguments.
  defp top_frame([{mod, fun, arity, location} | _rest]) when is_integer(arity) do
    Exception.format_stacktrace_entry({mod, fun, arity, location})
  end

  defp top_frame([{mod, fun, args, location} | _rest]) when is_list(args) do
    Exception.format_stacktrace_entry({mod, fun, length(args), location})
  end

  defp top_frame(_stacktrace), do: "unknown location"

  defp safe(reason) when is_exception(reason), do: Exception.message(reason)
  defp safe(reason) when is_atom(reason) or is_binary(reason), do: to_string(reason)
  defp safe(reason), do: inspect(reason, structs: false, limit: 5, printable_limit: 128)

  # One processor per scheduler is the wrong default here: this stage is
  # CPU-bound JSON work, but it shares the machine with the relay, whose
  # latency is the product.
  defp processor_concurrency,
    do: Settings.value!("observe.processor_concurrency")

  defp batch_size, do: Settings.value!("observe.batch_size")
  defp batch_timeout, do: Settings.value!("observe.batch_timeout_ms")
end
