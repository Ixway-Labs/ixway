defmodule Ixway.Observe.Retention do
  @moduledoc """
  Forgetting prompt content — and eventually the ledger itself — without
  forgetting what anything cost.

  `content_blocks` is deliberately global and un-tenanted — deduplication
  across requests, sessions, and tenants is the whole economic point, and on
  the reference corpus it collapses 1,041 positions into 150 rows. That same
  sharing is what makes an ordinary delete the wrong primitive: a block is
  referenced by every request that ever sent it, and removing the row would
  orphan the prefix index and invalidate every number derived from it.

  Retention therefore has four operations with very different blast radii:

  **`forget_content/2` removes the payload and keeps the identity.** The hash,
  the lengths, the section and role all survive, so the prefix graph, the
  attribution rows, and the flame tree are completely unaffected — the
  inspector simply stops being able to show you the text. This is the honest
  reading of the metadata-first capture posture: what is sensitive is the prompt,
  not the fact that a 4,000-character block existed at position 12.

  **`purge_raw_captures/2` drops verbatim bodies past their time box.** Raw
  captures are ~140 KB per request where a content block is a few hundred bytes,
  so `raw_captures` outgrows every other table by an order of magnitude. It is
  also the one the capture design explicitly requires — raw retention is
  "per-key, time-boxed, and off by default", and `virtual_keys.raw_capture` only
  ever implemented the per-key half. Deleting a capture costs the *readable*
  replay of that request (`mix ixway.reingest --rewalk`); it costs no derived
  number, because derivation runs at settlement from bytes in hand.

  **`prune_ledger/2` deletes `gateway_requests` rows past the ledger window,
  chain-aware**. The dependents — `raw_captures`,
  `request_blocks`, `block_sequences`, `request_messages`,
  `token_attributions`, `request_mcp_servers` (ADR-0296) — all carry
  `ON DELETE CASCADE` foreign keys, and the
  prune leans on them deliberately:
  one keyed batch delete on the ledger reclaims the whole dependency subtree
  atomically, in FK-declared order, with no window where a dependent points at
  a missing parent. Two references are `SET NULL` instead
  (`messages.first_request_id` and the self-referential `prefix_parent_id`);
  the latter needs help, because nulling a retained child's parent while its
  `prefix_delta` survives would violate
  `gateway_requests_prefix_delta_needs_parent` — so each batch explicitly
  demotes those children to the ineligible state (both NULL) first. Their
  attributed numbers are unaffected: attribution rows and
  `attribution_budget`/`attribution_basis` live on the child. A retained
  block sequence built on a request being deleted names that request's rows,
  so each batch writes those sequences out first (ADR-0146), the way a
  thread that extends a deleted one is (ADR-0144).

  The tamper-evident chain is why this is not a bare `DELETE WHERE old`. Rows
  are pruned only as a **contiguous `chain_seq` prefix**, and before the first
  delete the last-to-be-pruned row's `(chain_seq, row_hash)` is upserted into
  `chain_anchors` — advancing monotonically, never regressing. The audit
  (`Ixway.Observe.Chain.verify/1`) accepts a chain whose first retained row
  links to its anchor and still fails loudly on any gap the anchor does not
  cover. Anchor-then-delete, with seq-ascending atomic batches, means a crash
  at any point leaves a contiguous suffix the anchor vouches for — never an
  unverifiable chain.

  **`sweep_unreferenced/1` deletes blocks nothing points at any more.** Once
  `prune_ledger/2` exists this stops being a theoretical operation: cascaded
  `request_blocks` and `token_attributions` release their references, and
  blocks kept alive only by pruned traffic become reclaimable. A block is
  unreferenced only when *none* of `request_blocks`, `message_blocks`,
  `token_attributions` or `tool_calls` points at it — the accretion thread
  outlives the ledger rows that built it. No foreign key backs that up any
  more (ADR-0146); the sweep holds the lock every storage transaction shares.
  It is a storage reclaim, not a privacy control.

  ## Batching and the time budget

  Every delete and anti-join here works in keyed batches (`id IN (SELECT …
  LIMIT batch)`), committing per batch, with anti-joins written as
  `NOT EXISTS` rather than `NOT IN` — the form Postgres can keep on an index
  path past `work_mem`. A per-run time budget bounds the whole sweep: when it
  expires the run stops cleanly after the current batch and the next daily run
  continues where it left off. A single unbatched DELETE on a large table
  stops completing at all once it outgrows the statement timeout, and then
  fails identically every day forever — batches that always finish are what
  make retention an amortized cost instead of a cliff.

  All of this runs daily from `Ixway.Observe.RetentionSweep`, configured under
  `config :ixway, Ixway.Observe.Retention`. A nil window disables that sweep —
  and `ledger_days` defaults to nil, because the ledger is billing history and
  the OSS default must never silently delete it. An operator opts in.
  """

  import Ecto.Query

  alias Ixway.Observe.{Accretion, CapturePartitions, ContentBlock, RawCapture}
  alias Ixway.Observe.Blocks.{Sequence, Store}
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @default_batch_size 1_000
  @default_time_budget_ms :timer.minutes(10)

  @typedoc """
  Options shared by every sweep: `:batch_size` rows per keyed batch,
  `:deadline` an absolute `System.monotonic_time(:millisecond)` instant after
  which the sweep stops cleanly, `:time_budget_ms` to derive a deadline when
  none is given. Defaults come from `config :ixway, Ixway.Observe.Retention`.
  """
  @type sweep_opts :: [
          batch_size: pos_integer(),
          deadline: integer(),
          time_budget_ms: pos_integer()
        ]

  @doc """
  The absolute monotonic deadline for a sweep run.

  Built once per scheduled run and threaded through every operation, so the
  budget bounds the *run*, not each table — a ledger prune that needs the
  whole window must not be extended by starting the clock over per sweep.
  """
  @spec deadline(opts :: sweep_opts()) :: integer()
  def deadline(opts \\ []) do
    budget = opts[:time_budget_ms] || config(:sweep_time_budget_ms) || @default_time_budget_ms
    System.monotonic_time(:millisecond) + budget
  end

  @doc """
  Blanks the stored payload of every block last sent before `before`, and
  the text a web call's `tool_asked` reading kept (`Ixway.Observe.ToolAsked`),
  which is the agent's own words even where no body was stored.

  Returns the number of blocks whose payload was forgotten. Identity is
  untouched, so this is safe to run at any time and cannot change a single
  attributed token.
  """
  @spec forget_content(before :: DateTime.t(), opts :: sweep_opts()) :: non_neg_integer()
  def forget_content(%DateTime{} = before, opts \\ []) do
    deadline = resolve_deadline(opts)
    forgotten = forget_content_batch(before, batch_size(opts), deadline, 0)
    _asked = forget_asked_batch(DateTime.to_date(before), batch_size(opts), deadline, 0)
    forgotten
  end

  # The facts (hosts, counts) stay; the text goes, and `forgotten` keeps a
  # later send of the same block from writing it back.
  defp forget_asked_batch(before_day, batch, deadline, acc) do
    stale =
      from c in ContentBlock,
        where: fragment("? \\? 'text'", c.tool_asked),
        where: c.last_sent_on < ^before_day,
        select: c.hash,
        limit: ^batch

    {count, _returning} =
      Repo.update_all(
        from(c in ContentBlock,
          where: c.hash in subquery(stale),
          update: [
            set: [
              tool_asked:
                fragment(
                  "(? - 'text' - 'withheld') || '{\"forgotten\": true}'::jsonb",
                  c.tool_asked
                )
            ]
          ]
        ),
        []
      )

    continue(count, batch, deadline, acc, &forget_asked_batch(before_day, &1, &2, &3))
  end

  defp forget_content_batch(before, batch, deadline, acc) do
    # A block's age is the most recent request that sent it, not when we first
    # saw it: a tool definition shipped on every turn for a year is not stale
    # because it first appeared a year ago. That day is `last_sent_on`, which
    # the writer keeps (ADR-0146): once a request stores only the suffix of
    # its sequence, an inherited block's row belongs to the request that first
    # carried it, so an anti-join against the rows would forget a system
    # prompt sent a minute ago. A day's resolution keeps a block up to a day
    # longer than the window, never shorter. Each batch flips
    # content_omitted, which is what guarantees the next batch makes
    # progress.
    before_day = DateTime.to_date(before)

    stale =
      from c in ContentBlock,
        where: not c.content_omitted,
        where: c.last_sent_on < ^before_day,
        select: c.hash,
        limit: ^batch

    {count, _returning} =
      Repo.update_all(
        from(c in ContentBlock, where: c.hash in subquery(stale)),
        set: [
          content: nil,
          preview: nil,
          content_omitted: true,
          content_forgotten_at: DateTime.utc_now()
        ]
      )

    continue(count, batch, deadline, acc, &forget_content_batch(before, &1, &2, &3))
  end

  @doc """
  Deletes blocks no request, message, attribution or tool call references
  any more.

  Every referencing table is checked, not just `request_blocks`: the
  accretion thread (`message_blocks`), its tool calls and pinned
  attributions (`token_attributions`) outlive the pruned ledger rows. No
  foreign key backs this up any more (ADR-0146) — they cost a probe and a
  row lock on the busiest blocks for every reference written — so each batch
  holds `Blocks.Store.references_lock/0` exclusively, and a writer that has
  just seen a block exist commits the row naming it before the sweep can
  decide nothing does. `mix ixway.audit` samples recent references for a
  block that is missing.
  """
  @spec sweep_unreferenced(opts :: sweep_opts()) :: non_neg_integer()
  def sweep_unreferenced(opts \\ []) do
    sweep_unreferenced_batch(batch_size(opts), resolve_deadline(opts), 0)
  end

  defp sweep_unreferenced_batch(batch, deadline, acc) do
    # The stored rows are enough (ADR-0146): a block any sequence carries has
    # a row on the request that first stored it.
    unreferenced =
      from c in ContentBlock,
        as: :block,
        where:
          not exists(
            from rb in "request_blocks",
              where: rb.block_hash == parent_as(:block).hash,
              select: 1
          ),
        where:
          not exists(
            from mb in "message_blocks",
              where: mb.block_hash == parent_as(:block).hash,
              select: 1
          ),
        where:
          not exists(
            from ta in "token_attributions",
              where: ta.block_hash == parent_as(:block).hash,
              select: 1
          ),
        where:
          not exists(
            from t in "tool_calls",
              where:
                t.use_block_hash == parent_as(:block).hash or
                  t.result_block_hash == parent_as(:block).hash,
              select: 1
          ),
        select: c.hash,
        limit: ^batch

    {:ok, count} =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [Store.references_lock()])

        {count, _returning} =
          Repo.delete_all(from c in ContentBlock, where: c.hash in subquery(unreferenced))

        count
      end)

    continue(count, batch, deadline, acc, &sweep_unreferenced_batch/3)
  end

  # The three label tiers and the anchor table that keeps each alive. Raw
  # table names rather than the `Ixway.Observe.Extract.*` schemas: retention
  # has no other reason to depend on the extraction context, and the two
  # tables it reads here are an id and a foreign key.
  @insight_tiers [
    {"turn_insights", "labeled_turns", :turn_insight_id},
    {"call_insights", "labeled_calls", :call_insight_id},
    {"session_insights", "labeled_sessions", :session_insight_id},
    # A fingerprint is a distillation like a label — it outlives its
    # content's bytes but not its window, and is collected once nothing
    # anchors it.
    {"turn_fingerprints", "fingerprinted_turns", :turn_fingerprint_id}
  ]

  @doc """
  Deletes labels that anchor nothing and are past `before` (ADR-0035).

  ADR-0031's contract is that an insight row survives its content's *bytes* —
  a label distilled from a turn outlives the retention of that turn's text,
  which is the whole point of distilling it. It is not that a label survives
  its content's *window*. Nothing collected these before, so every re-derive
  added permanently to a population no reader reaches: unbounded growth, and
  an audit noise floor that only ever rose.

  Two conditions, and both are necessary. **Anchoring nothing** means, by
  construction, that no live turn, call, or session points at the row — a
  label a reader can still reach is never touched here, whatever happened to
  the bytes behind it, which is the ADR-0031 promise intact. **Past the
  window** ties collection to policy rather than to an operational action:
  the caller passes the same boundary the content sweep uses, so a
  deployment that retains content forever retains labels forever, which is
  the answer it already gave.

  Work products are collected with their insight by the cascading foreign
  key, not by a second pass.

  Returns the number of insight rows deleted across all three tiers.
  """
  @spec sweep_superseded_insights(before :: DateTime.t(), opts :: sweep_opts()) ::
          non_neg_integer()
  def sweep_superseded_insights(%DateTime{} = before, opts \\ []) do
    batch = batch_size(opts)
    deadline = resolve_deadline(opts)

    Enum.reduce(@insight_tiers, 0, fn {insights, anchors, key}, acc ->
      acc + superseded_batch(insights, anchors, key, before, batch, deadline, 0)
    end)
  end

  defp superseded_batch(insights, anchors, key, before, batch, deadline, acc) do
    superseded =
      from i in insights,
        as: :insight,
        where: i.inserted_at < ^before,
        where:
          not exists(
            from a in anchors,
              where: field(a, ^key) == parent_as(:insight).id,
              select: 1
          ),
        select: i.id,
        limit: ^batch

    {count, _returning} = Repo.delete_all(from i in insights, where: i.id in subquery(superseded))

    continue(
      count,
      batch,
      deadline,
      acc,
      &superseded_batch(insights, anchors, key, before, &1, &2, &3)
    )
  end

  @doc """
  Deletes the capture chunks no remaining capture can name (ADR-0144).

  A chunk is dated the day of the latest capture that referenced it
  (`Ixway.Observe.CaptureBody.put_chunks/2`), so one dated before the
  oldest remaining capture was written is named by no capture left —
  whichever path removed the ones that did, this purge or the ledger's
  cascade. No reference scan, and no index on the chunk lists: the date is
  the whole of the proof. With no capture left at all the cutoff is today,
  because a capture being written now dates its chunks today before it
  reads them.
  """
  @spec sweep_capture_chunks(opts :: sweep_opts()) :: non_neg_integer()
  def sweep_capture_chunks(opts \\ []) do
    cutoff =
      case Repo.one(from c in RawCapture, select: min(c.inserted_at)) do
        nil -> Date.utc_today()
        oldest -> DateTime.to_date(oldest)
      end

    sweep_capture_chunks_batch(cutoff, batch_size(opts), resolve_deadline(opts), 0)
  end

  defp sweep_capture_chunks_batch(cutoff, batch, deadline, acc) do
    stale =
      from c in "capture_chunks",
        where: c.last_referenced_on < ^cutoff,
        select: c.hash,
        limit: ^batch

    {count, _returning} =
      Repo.delete_all(from c in "capture_chunks", where: c.hash in subquery(stale))

    continue(count, batch, deadline, acc, &sweep_capture_chunks_batch(cutoff, &1, &2, &3))
  end

  @doc """
  Deletes raw captures for requests made before `before`.

  Returns the number of captures purged. The `gateway_requests` row, its
  usage, its cost and every derived table survive — only the verbatim bytes
  go.

  A day partition written wholly before `before` is dropped whole
  (ADR-0146): a capture is written at or after the request it records, so
  every capture in it is of a request made before the cutoff. What is left —
  captures written after the day of their request, and the default
  partition's — goes a keyed batch at a time, as everything did before.
  """
  @spec purge_raw_captures(before :: DateTime.t(), opts :: sweep_opts()) :: non_neg_integer()
  def purge_raw_captures(%DateTime{} = before, opts \\ []) do
    dropped = CapturePartitions.drop_before(before)
    dropped + purge_raw_captures_batch(before, batch_size(opts), resolve_deadline(opts), 0)
  end

  defp purge_raw_captures_batch(before, batch, deadline, acc) do
    # Scoped by the request's own `requested_at` rather than the capture's
    # `inserted_at`: a re-ingested envelope writes a fresh capture row for an
    # old request, and the time box belongs to when the traffic happened.
    stale =
      from c in RawCapture,
        join: g in "gateway_requests",
        on: g.id == c.gateway_request_id,
        where: g.requested_at < ^before,
        select: c.id,
        limit: ^batch

    {count, _returning} = Repo.delete_all(from c in RawCapture, where: c.id in subquery(stale))

    continue(count, batch, deadline, acc, &purge_raw_captures_batch(before, &1, &2, &3))
  end

  @doc """
  Prunes `gateway_requests` rows older than `before`, chain by chain, keeping
  every chain verifiable.

  Per chain, strictly in this order: find the newest prunable row — the end of
  the longest `chain_seq` prefix in which *every* row is past retention (rows
  settle out of `requested_at` order, so a newer-seq old row behind a retained
  one waits for a later run; contiguity beats completeness) — then advance the
  chain's anchor to that row's `(seq, row_hash)`, and only then delete, in
  seq-ascending keyed batches. Anchor-before-delete is the crash-safety
  argument: at every intermediate state the retained rows are a contiguous
  suffix whose left edge the anchor covers, so `Chain.verify/1` never reports
  a deliberate prune as tampering.

  Dependents are reclaimed by their `ON DELETE CASCADE` foreign keys — see
  the moduledoc for why that is deliberate, and for the one `SET NULL` edge
  (`prefix_parent_id`) each batch clears by hand.

  Returns the number of ledger rows deleted (cascaded dependents are not
  counted — Postgres does not report them).
  """
  @spec prune_ledger(before :: DateTime.t(), opts :: sweep_opts()) :: non_neg_integer()
  def prune_ledger(%DateTime{} = before, opts \\ []) do
    batch = batch_size(opts)
    deadline = resolve_deadline(opts)

    chains =
      Repo.all(
        from r in "gateway_requests",
          where: r.requested_at < ^before,
          distinct: true,
          order_by: r.chain_id,
          select: r.chain_id
      )

    Enum.reduce_while(chains, 0, fn chain_id, acc ->
      if expired?(deadline),
        do: {:halt, acc},
        else: {:cont, acc + prune_chain(chain_id, before, batch, deadline)}
    end)
  end

  defp prune_chain(chain_id, before, batch, deadline) do
    case prunable_boundary(chain_id, before) do
      nil ->
        0

      %{seq: seq, hash: hash} ->
        anchor_seq = advance_anchor(chain_id, seq, hash)
        delete_prefix(chain_id, anchor_seq, batch, deadline, 0)
    end
  end

  # The newest row of the longest all-old seq prefix. `first_kept` is the
  # minimum retained seq, so by construction every seq below it is past
  # retention; nil means the whole chain is.
  defp prunable_boundary(chain_id, before) do
    first_kept =
      Repo.one(
        from r in "gateway_requests",
          where: r.chain_id == ^chain_id and r.requested_at >= ^before,
          select: min(r.chain_seq)
      )

    newest =
      from r in "gateway_requests",
        where: r.chain_id == ^chain_id,
        order_by: [desc: r.chain_seq],
        limit: 1,
        select: %{seq: r.chain_seq, hash: r.row_hash}

    newest = if first_kept, do: where(newest, [r], r.chain_seq < ^first_kept), else: newest

    Repo.one(newest)
  end

  # Upserts the chain's anchor, advancing only — an anchor that regressed
  # would re-accuse rows a previous run already vouched for. Returns the
  # anchor actually in force, which is what deletion must target.
  defp advance_anchor(chain_id, seq, hash) do
    now = DateTime.utc_now()

    advance =
      from a in "chain_anchors",
        where: a.anchor_seq < ^seq,
        update: [set: [anchor_seq: ^seq, anchor_row_hash: ^hash, pruned_at: ^now]]

    Repo.insert_all(
      "chain_anchors",
      [%{chain_id: chain_id, anchor_seq: seq, anchor_row_hash: hash, pruned_at: now}],
      on_conflict: advance,
      conflict_target: [:chain_id]
    )

    Repo.one!(from a in "chain_anchors", where: a.chain_id == ^chain_id, select: a.anchor_seq)
  end

  defp delete_prefix(chain_id, anchor_seq, batch, deadline, acc) do
    if expired?(deadline) do
      acc
    else
      # Seq-ascending so any interruption leaves the retained rows a
      # contiguous suffix under the anchor — the shape verify accepts.
      ids =
        Repo.all(
          from r in "gateway_requests",
            where: r.chain_id == ^chain_id and r.chain_seq <= ^anchor_seq,
            order_by: [asc: r.chain_seq],
            limit: ^batch,
            select: r.id
        )

      delete_batch(chain_id, anchor_seq, batch, deadline, acc, ids)
    end
  end

  defp delete_batch(_chain_id, _anchor_seq, _batch, _deadline, acc, []), do: acc

  defp delete_batch(chain_id, anchor_seq, batch, deadline, acc, ids) do
    # `prefix_parent_id` cascades as SET NULL, but the FK action cannot also
    # clear `prefix_delta`, and a delta without a parent violates
    # gateway_requests_prefix_delta_needs_parent — the whole batch delete
    # would abort. Demote retained children to the ineligible state first;
    # their attribution rows and stored budgets are untouched.
    Repo.update_all(
      from(r in "gateway_requests", where: r.prefix_parent_id in ^ids),
      set: [prefix_parent_id: nil, prefix_delta: nil, prefix_link: nil]
    )

    # A retained thread that extends one being deleted is read through the
    # messages its ancestors minted, and deleting them clears
    # `first_request_id` (ADR-0144). Written out while the ancestors are
    # still here, the thread stops needing them.
    Repo.all(
      from r in "gateway_requests",
        where: r.thread_parent_id in ^ids and r.id not in ^ids,
        select: type(r.id, Ecto.UUID)
    )
    |> Accretion.materialize_threads()

    # The same for block sequences (ADR-0146): a retained sequence built on
    # one being deleted names its rows, which the delete cascades away.
    Sequence.release(ids)

    {count, _returning} = Repo.delete_all(from r in "gateway_requests", where: r.id in ^ids)

    delete_prefix(chain_id, anchor_seq, batch, deadline, acc + count)
  end

  @doc """
  How much payload is currently held, and how much has been forgotten.
  """
  @spec stats() :: map()
  def stats do
    Repo.one(
      from c in ContentBlock,
        select: %{
          blocks: count(c.hash),
          with_content: filter(count(c.hash), not c.content_omitted),
          omitted: filter(count(c.hash), c.content_omitted and is_nil(c.content_forgotten_at)),
          forgotten: filter(count(c.hash), not is_nil(c.content_forgotten_at)),
          content_bytes: sum(fragment("octet_length(?)", c.content))
        }
    )
  end

  @doc "Prunes receipts acknowledged more than 30 days ago in separately committed batches."
  @spec prune_usage_receipts(opts :: sweep_opts()) :: non_neg_integer()
  def prune_usage_receipts(opts \\ []) do
    deadline = resolve_deadline(opts)
    # Leave most of the shared daily budget available for capture and content retention.
    now = System.monotonic_time(:millisecond)
    slice = div(max(deadline - now, 0), 10)
    if slice > 0, do: receipt_batch(batch_size(opts), now + slice, 0), else: 0
  end

  defp receipt_batch(batch, deadline, acc) do
    %{num_rows: count} =
      Repo.query!(
        """
        DELETE FROM usage_receipts WHERE id IN (
          SELECT id FROM usage_receipts
          WHERE acknowledged_at < statement_timestamp() - interval '30 days'
          ORDER BY acknowledged_at LIMIT $1 FOR UPDATE SKIP LOCKED
        )
        """,
        [batch]
      )

    continue(count, batch, deadline, acc, &receipt_batch/3)
  end

  # A short batch means the table is drained; a full one past the deadline
  # means the next daily run continues. Either way the batch that already ran
  # is kept — the budget bounds new work, it does not roll back done work.
  defp continue(count, batch, deadline, acc, next) do
    if count < batch or expired?(deadline),
      do: acc + count,
      else: next.(batch, deadline, acc + count)
  end

  defp expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp resolve_deadline(opts), do: opts[:deadline] || deadline(opts)

  defp batch_size(opts), do: opts[:batch_size] || config(:sweep_batch_size) || @default_batch_size

  defp config(:sweep_batch_size), do: Settings.value!("retention.sweep_batch_size")

  defp config(:sweep_time_budget_ms),
    do: Settings.value!("retention.sweep_time_budget_ms")
end
