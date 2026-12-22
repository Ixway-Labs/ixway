defmodule Ixway.Observe.TokenizeWorker do
  @moduledoc """
  Counts newly-stored blocks with the local tokenizer on a schedule
  (config.exs cron, beside the retention sweep and the nightly re-cluster).

  On the cron rather than in `Ixway.Observe.Derive` on purpose. Tokenizing is
  bounded work over *distinct* blocks, and blocks dedupe hard — a day of
  traffic adds far fewer of them than it adds requests — so a periodic sweep
  costs a fraction of what per-request counting would, and a slow or missing
  tokenizer can never hold up derivation.

  A node with no tokenizer configured skips quietly: the cron fires
  everywhere, and being off is configuration rather than a fault to retry
  into. That is also the honest answer to "why is nothing measured yet" —
  unconfigured means unconfigured, not broken.

  ## Counting, then re-deriving what the count changed

  Counting a block changes nothing on its own. Attribution ran at derivation,
  before this pass existed for that block, and it is replace-on-derive — so
  the span keeps the `estimate` it settled on until something re-derives it.
  Nothing did, which is why the tier reached history through
  `mix ixway.reingest` and never reached live traffic (ADR-0078).

  So a run counts, then enqueues the requests whose estimate rows the counts
  have made stale. `Ixway.Observe.RepinWorker` runs behind it to restore the
  `count_tokens` pins that re-derivation removes.

  ## The retry, and why the cron is the right place for it

  A tokenizer that is *named* and will not load is a fault, and it used to be
  indistinguishable from one that was never named: `Tokenize.run/1` answered
  `{:error, :unconfigured}` for both, this worker returned `:ok`, and
  `Ixway.Observe.Tokenizer`'s memoized failure meant every later run answered
  the same way. A hub unreachable for one minute took the tier down until the
  node restarted, with no log line after the first and no metric at all.

  The split is now `:unconfigured` against `:unavailable`, and this worker
  drops the memo on the second. An hourly cadence is the whole retry policy —
  the file is ~9MB and the pass runs hourly anyway, so anything tighter
  would re-fetch on a schedule nobody asked for.

  It also publishes what the tier is actually achieving, because "configured"
  and "working" were only ever visible as attribution rows quietly settling as
  `estimate`.
  """

  use Oban.Worker, queue: :derive, max_attempts: 3

  alias Ixway.Metrics
  alias Ixway.Observe.{Derive, Tokenize, Tokenizer}

  # One cycle's worth of re-derivation. The first run after ADR-0078 ships has
  # the whole backlog in front of it, and derivation shares its queue with
  # live traffic — so the backlog drains over hours rather than in one batch
  # that competes with the requests being settled right now.
  @restale_limit 2_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Tokenize.run(limit: args["limit"]) do
      {:ok, _report} ->
        cover()
        restale(args["restale_limit"] || @restale_limit)

      # Off is configuration, not a fault to retry into. Reloading here would
      # put a fetch attempt on the cron of every deployment that opted out.
      {:error, :unconfigured} ->
        :ok

      # Configured and would not load. `Ixway.Observe.Tokenizer` memoizes that
      # failure on purpose — a backfill must not retry a dead fetch once per
      # block — and nothing cleared it, so a hub that was briefly unreachable
      # disabled the tier until the node restarted, silently, because
      # `Tokenize.run/1` reported it the same way it reports "off". Dropping
      # the memo turns the hourly cron into the retry it always looked like.
      {:error, :unavailable} ->
        Metrics.inc("ixway_observe_tokenizer_reloads_total", reason: fault())
        Tokenizer.reload()
        :ok
    end
  end

  # Re-derivation is enqueued rather than run here: `Ixway.Observe.Derive` is
  # the one path that writes attribution, and a second one would be a second
  # definition of what a derived row is.
  # Two values and no more. The transport's own failure reason is an
  # arbitrary string — a path, an OS error — and putting it on a label would
  # let a flapping environment mint series without bound. The split that
  # matters to an operator is "fix the configuration" against "fix the
  # environment", and that is all this says.
  defp fault do
    case Tokenizer.unavailable_reason() do
      :no_revision -> "no_revision"
      _transport -> "load_failed"
    end
  end

  # A database-wide property, so every node publishes the same value — read it
  # with max or avg, never sum. Set here rather than at scrape time because
  # `/metrics` must not run a count over `content_blocks` per scrape.
  defp cover do
    case Tokenize.coverage() do
      nil -> :ok
      ratio -> Metrics.set("ixway_observe_block_token_coverage", [], ratio)
    end
  end

  defp restale(limit) do
    case Tokenizer.id() do
      nil ->
        :ok

      id ->
        id
        |> Tokenize.stale_requests(limit)
        |> Derive.enqueue_all()
    end
  end
end
