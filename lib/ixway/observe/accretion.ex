defmodule Ixway.Observe.Accretion do
  @moduledoc """
  Turns a stream of full-history requests into each unique message once.

  Every request replays its entire conversation, so nesting messages under the
  request that carried them repeats each one under every later call — O(n²)
  nodes over a session. Accretion stores each unique message once, which is
  O(n) and maps 1:1 onto per-turn delta attribution. On the reference corpus
  26 main-agent message positions collapse to 10 rows and 34 subagent
  positions to 11.

  ## Matching is content-keyed, and scoped to the branch

  Two rules, and the second is the one the corpus corrected:

  **By content, never by position.** Any history divergence — an edit, a
  rewind, a compaction, a harness one-shot slipping into the thread — shifts
  every later index. Positional matching turns that into a permanent
  misalignment where each subsequent request re-inserts its whole tail. The
  ablation is measurable here: matching by index produces the same *number* of
  main-agent rows and a **different set** of them, which is why the tests
  assert identities rather than counts.

  **Against the prefix parent's thread, not a per-agent pool.** The message
  thread is genuinely a tree: three requests extend the same parent, and one
  child's block sequence is absent from the others entirely, so no
  candidate-ordering policy could linearize them. A per-agent pool silently
  consumes rows belonging to an abandoned branch and measures 8 rows where the
  answer is 10.

  ## Order independence, the second time

  The prefix graph got order independence for free: its candidate scan reads
  only columns written at settlement. Accretion cannot — it inherits its parent's
  *accreted thread*, which is derived. Deriving a child first would leave it
  nothing to inherit, and accretion would silently degenerate into
  per-request counting.

  That is not hypothetical. It is exactly where an earlier "5 subagent turns"
  count came from: in a non-topological order the subagent's 11 rows and 1 turn
  become 34 rows and 5. So `accrete/1` **ensures its parent first**,
  recursively. Order independence by construction rather than by scheduling.

  ## The inherited prefix is trusted, verified at its boundary

  Re-hashing the whole replayed history on every request made a session of n
  requests cost O(n²) canonicalize-and-hash work — rediscovering,
  message by message, exactly the thread the prefix parent had already
  resolved. A request with a prefix edge provably replays its parent's
  visible *block* sequence, so the parent's thread is adopted positionally
  and only the suffix beyond it is walked. The proof is about blocks and the
  adoption is about messages, so the message-level claim is verified where it
  can break: the replayed message at the parent thread's tail position must
  hash to the tail row's identity. A mismatch means the client edited,
  truncated, or regrouped its history — the fallback is the full
  content-keyed walk, counted via `[:ixway, :observe, :accretion_fallback]`
  so traffic that defeats the fast path shows up as a number instead of as
  silent quadratic load.

  ## A thread is its parent's plus what it added (ADR-0144)

  A request's thread used to be copied whole into `request_messages` on every
  turn — the conversation again, as rows, ~140 a request on the load lane.
  On the fast path it is exactly its parent's thread plus the messages it
  minted, and those already carry `first_request_id`, so the request records
  only a summary: `thread_parent_id`, `thread_len`, `serving_turn_id` (the
  turn its last boundary opened) and `thread_tail_id`. That summary is also
  all the next request reads — the length to skip, the tail to verify, the
  boundary to carry — so the fast path reads no thread at all. A root mints
  every message it carries and needs no rows either.

  Only the fallback walk writes `request_messages`: it can adopt existing
  messages out of order, which a parent-plus-suffix cannot express. It also
  stops the chain — `thread_parent_id` is NULL on it — so reconstructing a
  thread (`thread_rows/1`, which only the fallback itself needs) walks the
  parents up to the first request with explicit rows or none, and appends
  each one's minted messages in order. Requests accreted before this keep
  their rows, and are explicit threads in exactly that sense.

  ## A prompt is a thread too

  A legacy `/v1/completions` body states `prompt`, a string, and no
  `messages`. Reading `body["messages"]` off one yields `[]`, and the request
  is marked accreted over an empty thread — spend that no turn, session view,
  or purpose split can place. `Ixway.Observe.PromptThread` reads the prompt
  back into the conversation it was rendered from where it recognises the
  template and holds it as one message where it does not, and the resulting
  rows carry `provenance` so a reader can tell the two apart (ADR-0036).

  ## And so is an `input` list

  The same hole, one dialect over. A Responses body (Codex CLI) states its
  whole conversation in `input` and no `messages` at all, so it read as a
  thread of zero (ADR-0075). It was survivable only by accident: the
  classifier filed those same bodies `{:utility, :probe}` — it read `tools`
  and `max_tokens` off a body that states neither — so `Stored.accretable?/1`
  refused them and nothing was written.

  **That accident is why the two fixes ship together.** Make Codex traffic
  `in_thread` while this function still cannot read an `input` body and
  `Stored.accretable?/1` passes, `thread_messages/1` returns `[]`, `unreadable?/2`
  says false because the capture *is* present, and `write_accretion` marks
  the request done over an empty thread — permanently, because
  `Stored.accretable?/1` requires a nil `accreted_at`. That is precisely the
  4,492-request failure the `unreadable?/2` comment below records, re-armed.

  ## Concurrency

  Accretion of one session is serialized by a transaction-scoped advisory
  lock, because nothing in the schema does it: `messages` indexes `identity`
  without a unique constraint, since a repeated identity is *legal* — the
  same content can appear twice in a thread and the walk consumes matches
  FIFO. Two derive jobs for one session can therefore each decide a message
  is new and each insert it, with no constraint to object. The queue has
  always run five wide, so the race has always been reachable; bulk
  re-derivation is what makes it likely, being exactly the workload that puts
  many requests of one session in flight at once.

  The lock is keyed on the session, so concurrent sessions still run in
  parallel, and it is re-entrant, so `ensure_parent/1`'s recursive call into
  a same-session parent takes it again harmlessly. The surrounding
  transaction is the other half: the message insert, the thread write, the
  tool-call absorb and `mark_accreted/2` were four statements that could
  half-apply, and a crash now leaves the request un-accreted and retryable
  rather than marked done over a partial thread.

  A contended job retries for up to a second, in separate short
  transactions, before it snoozes. Live contention is between one session's
  overlapping requests and lasts milliseconds. A snooze there cost the loser
  five seconds, and losers that snoozed together contended again together.
  Contention that outlasts the wait is a rebuild, and the slot goes back to
  the queue as before.

  **The suite cannot cover the serialization.** `Ecto.Adapters.SQL.Sandbox`
  multiplexes every process onto one connection, so concurrent accretion is
  unreachable in a test and the lock is trivially re-entrant there — a test
  would pass whether or not the lock existed. What the suite covers is that
  the lock changes nothing about single-threaded accretion, and, by holding
  the lock from a connection outside the sandbox, how a contended job waits
  and snoozes. The serialization itself is verified by `mix ixway.audit`
  against real traffic (ADR-0015).

  ## Auxiliary analysis (ADR-0188)

  `extract.include_utility` and `extract.include_compaction` allow retained
  requests of those classes to mint isolated analysis lanes. The lane is one
  request, its newest turn only; it never inherits or supplies a conversation
  thread. The request's class and `in_thread` remain settlement truth. These
  lanes schedule extraction, not fingerprinting or routing advice. Missing
  capture, missing boundary and interrupted responses still decline analysis.

  ## What this corpus does not test

  **FIFO duplicate consumption.** A reference implementation consumes matches
  FIFO so the Nth repeat of an identity maps to the Nth stored row. Measured
  here: **no identity appears twice within a single request's message list**,
  across all 15 exchanges. A naive "match the one stored row" implementation
  would score identically on every assertion. The FIFO is kept because the
  reference implementation needed it, but this corpus does not exercise it.

  **The thinking strip.** Stripping thinking blocks from message identity is
  currently a no-op, and for a measured reason: every request sends
  `context_management` with `clear_thinking` set to `keep: "all"`, so nothing
  is ever cleared and thinking blocks replay byte-identically forever. The
  strip is defensive against a client that *does* clear, not load-bearing
  today.
  """

  import Ecto.Query

  alias Ixway.Dialect.Gemini
  alias Ixway.Dialect.Responses
  alias Ixway.Dialect.Responses.ToolOutcome

  alias Ixway.Observe.Accretion.Stored

  alias Ixway.Observe.{
    Agent,
    Agents,
    Blocks,
    Blocks.Sequence,
    Identity,
    InvocationAttribution,
    Message,
    MessageBlock,
    Output,
    OutputAttribution,
    Outputs,
    PromptThread,
    RequestBlock,
    RequestMessage,
    Routing.External.Advisory,
    ToolCalls,
    Tree
  }

  alias Ixway.Observe.Extract
  # Not folded into the `Ixway.Observe.{...}` block above: that block already
  # aliases `Routing.External.Advisory` as `Advisory`, and a second module
  # whose last segment is `Advisory` would collide with it.
  alias Ixway.Observe.Routing.Classifier.Advisory, as: ClassifierAdvisory
  alias Ixway.Repo

  @identity_prefix "ixway.message.v1\n"

  @doc """
  Accretes one request's message thread, ensuring its prefix parent first.

  Returns the number of newly created message rows.
  """
  # Namespaces the advisory lock so it cannot collide with another subsystem's.
  @accretion_lock_class 20_260_804
  # A reset clears a whole session; its cascading deletes outlast the default.
  @reset_opts [timeout: 600_000]

  # Short: contention means another worker is mid-accretion on this session,
  # which is seconds, not minutes.
  @lock_snooze_seconds 5

  # Live traffic contends for far less than a snooze. One session's
  # overlapping requests settle together, their derive jobs reach accretion
  # together, and the holder is done in milliseconds. Snoozing every loser
  # straight away made them a convoy: jobs snoozed in the same instant are
  # staged by the same Oban stager tick, run side by side again, and all but
  # one snooze again, so the k-th of them waited about k x 5s. A session of
  # parallel streams then took 15s or more to derive. A holder that is still
  # busy after this wait is a bulk rebuild, and the snooze applies as before.
  @lock_wait_ms 1_000
  @lock_retry_ms 50

  @spec accrete(request :: map(), body :: map()) ::
          {:ok, non_neg_integer()} | :skip | {:snooze, pos_integer()}
  def accrete(request, body) do
    if Stored.accretable?(request) do
      with_unaccreted_lock(request, fn ->
        do_accrete(request, body_source(body), thread_summary(request))
      end)
    else
      :skip
    end
  end

  @doc """
  Accretes one request from its stored input blocks rather than its capture
  (ADR-0146).

  `input` is the request's input reconstruction, as
  `Ixway.Observe.Blocks.Sequence.input_blocks/1` reads it. Settlement hashed
  those blocks from the same stored bytes this module used to reassemble and
  walk again on every derive, so the hashes agree by construction (ADR-0076);
  what the blocks do not carry is read only for the messages this request
  can mint — the stored content of their tool blocks. The capture is read
  instead when the blocks cannot say what a message was: a prompt body,
  whose thread is reconstructed from a template; a message with no blocks,
  whose role only the body states; or a tool block whose content is gone.

  No capture is required (ADR-0278): with capture off the thread is built
  from block identities alone, and tool calls from the call metadata stored
  beside them. A capture, when there is one, still answers what neither can.
  """
  @spec accrete_stored(request :: map(), input :: [map()]) ::
          {:ok, non_neg_integer()} | :skip | {:snooze, pos_integer()}
  def accrete_stored(request, input) do
    if Stored.accretable?(request) do
      with_unaccreted_lock(request, fn ->
        accrete_from(request, input, thread_summary(request))
      end)
    else
      :skip
    end
  end

  defp accrete_from(request, input, parent) do
    case stored_source(request, input, parent) do
      {:ok, source} ->
        do_accrete(request, source, parent)

      # Counted, like the fallback walk: a deployment whose accretion reads
      # captures is paying for them again, and should see it.
      :unavailable ->
        :telemetry.execute(
          [:ixway, :observe, :accretion_capture_read],
          %{count: 1},
          %{request_id: request.id}
        )

        request = Stored.read_body(request)
        do_accrete(request, body_source(request.body), parent)
    end
  end

  # `Stored.accretable?/1` read `accreted_at` from a row loaded before the lock.
  # Under the lock it is asked again, of the table: the holder this job
  # waited for may have accreted the same request — a break root ensures its
  # thread reference, a derive its prefix parent, inline — and accreting
  # from the stale snapshot would mint its messages a second time and
  # collide with its own thread rows.
  defp with_unaccreted_lock(request, fun),
    do: with_session_lock(request.derived_session_id, fn -> unless_accreted(request, fun) end)

  defp unless_accreted(request, fun) do
    if Repo.exists?(
         from r in "gateway_requests",
           where: r.id == ^Ecto.UUID.dump!(request.id) and not is_nil(r.accreted_at)
       ) do
      :skip
    else
      with :ok <- ensure_parent(request), do: fun.()
    end
  end

  # `try` rather than a blocking acquire: a bulk re-derive puts thousands of
  # one session's requests on the queue at once, so a blocking acquire would
  # park all but one inside open transactions, holding pool connections for
  # as long as the session takes to rebuild. Backing off frees the slot for
  # another session. See "Concurrency" in the moduledoc.
  #
  # The outermost acquisition retries for a moment first, each attempt its
  # own short transaction so no connection is held between them. Nested
  # (`ensure_parent/1`) acquisitions still try once: the caller already holds
  # a session lock, and waiting while holding it could stall another worker.
  defp with_session_lock(session_id, fun) do
    deadline =
      if Repo.in_transaction?(),
        do: nil,
        else: System.monotonic_time(:millisecond) + @lock_wait_ms

    with_session_lock(session_id, fun, deadline)
  end

  defp with_session_lock(session_id, fun, deadline) do
    case Repo.transaction(fn -> locked_run(session_id, fun) end) do
      {:ok, :contended} -> retry_or_snooze(session_id, fun, deadline)
      {:ok, result} -> result
      {:error, reason} -> raise "accretion transaction failed: #{inspect(reason)}"
    end
  end

  defp retry_or_snooze(_session_id, _fun, nil), do: {:snooze, @lock_snooze_seconds}

  defp retry_or_snooze(session_id, fun, deadline) do
    # The last sleep is clipped to the deadline, not skipped when a whole
    # retry interval no longer fits, so the holder is waited on for the full
    # `@lock_wait_ms` rather than anywhere from `@lock_wait_ms - @lock_retry_ms`.
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 ->
        Process.sleep(min(@lock_retry_ms, remaining))
        with_session_lock(session_id, fun, deadline)

      _expired ->
        {:snooze, @lock_snooze_seconds}
    end
  end

  # A derive job's write, so it need not wait for its WAL to reach disk:
  # the job's completion vouches for it (`Ixway.Repo.commit_without_flush!/0`).
  defp locked_run(session_id, fun) do
    Repo.commit_without_flush!()
    if lock_taken?(session_id), do: fun.(), else: :contended
  end

  defp lock_taken?(session_id) do
    %Postgrex.Result{rows: [[taken?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock($1, $2)", [
        @accretion_lock_class,
        :erlang.phash2(session_id)
      ])

    taken?
  end

  @doc """
  Clears a session's accreted thread so it can be rebuilt.

  Accretion is **not** idempotent the way the rest of derivation is, and it
  cannot be: message rows are shared by every request whose thread contains
  them, so re-running one request cannot delete "its" rows without cutting
  every branch that inherited them. `accrete/2` therefore skips a request that
  has already been accreted, and rebuilding means clearing the whole session
  first — the unit that is internally consistent.

  Also the reconciliation point for the session counters that are guarded
  increments the rest of the time — see the recounts at the end.
  """
  @spec reset(session_id :: Ecto.UUID.t()) :: :ok
  def reset(session_id) do
    # One transaction under the session's accretion lock. Run statement by
    # statement, a timeout part way (deleting a large session's agents can
    # cascade for well over the default 15s) left messages deleted but the
    # agents and `accreted_at` in place, so re-derivation skipped a thread
    # that no longer existed. The lock is the blocking form of the one
    # `accrete/2` tries, so a concurrent derive waits rather than interleaves.
    {:ok, :ok} =
      Repo.transaction(
        fn ->
          Repo.query!(
            "SELECT pg_advisory_xact_lock($1, $2)",
            [@accretion_lock_class, :erlang.phash2(session_id)],
            @reset_opts
          )

          reset_locked(session_id)
        end,
        @reset_opts
      )

    :ok
  end

  defp reset_locked(session_id) do
    agent_ids =
      Repo.all(from(a in Agent, where: a.session_id == ^session_id, select: a.id), @reset_opts)

    # `outputs` points at the agent, turn, and tool call being removed. Letting
    # PostgreSQL nilify all three through independent cascading paths can make
    # one RI action update a row after another path has already deleted its
    # referenced tool call. Clear the explicitly ephemeral pointers first;
    # `(session_id, tool_use_id)` remains the durable re-anchoring identity.
    Repo.update_all(
      from(o in Output, where: o.session_id == ^session_id),
      [set: [agent_id: nil, turn_id: nil, tool_call_id: nil]],
      @reset_opts
    )

    Repo.update_all(
      from(at in OutputAttribution, where: at.session_id == ^session_id),
      [set: [turn_id: nil, tool_call_id: nil]],
      @reset_opts
    )

    Repo.delete_all(from(m in Message, where: m.agent_id in ^agent_ids), @reset_opts)
    Repo.delete_all(from(a in Agent, where: a.id in ^agent_ids), @reset_opts)

    Repo.update_all(
      from(r in "gateway_requests",
        where: r.derived_session_id == ^Ecto.UUID.dump!(session_id)
      ),
      [
        set: [
          accreted_at: nil,
          inline_derive_version: 0,
          derived_agent_id: nil,
          thread_parent_id: nil,
          thread_len: nil,
          serving_turn_id: nil,
          thread_tail_id: nil
        ]
      ],
      @reset_opts
    )

    # Reset is the rebuild entry point (`mix ixway.reingest
    # --reset-accretion`), which makes it the reconciler for the counters
    # `Derive` maintains by guarded increment (`Identity.touch/3`,
    # `Tree.shift_total/2`). Re-derivation after a reset moves neither — no
    # request changes session membership and re-attribution is a delta of
    # zero — so the exact recounts happen here, and "reingest converges to
    # exact counts" is a property rather than a hope.
    Identity.recount(session_id)
    Tree.record_total(session_id)

    :ok
  end

  @doc """
  The identity a message is matched by.

  sha256 over the role and the message's **prefix-visible** block hashes. The
  encoding is pinned here — raw hash bytes, length-prefixed — because a
  hex-vs-binary join produces entirely different literals for the same content,
  and a golden test written against one encoding fails against the other while
  both are "correct".
  """
  @spec message_identity(role :: String.t(), block_hashes :: [binary()]) :: binary()
  def message_identity(role, block_hashes) do
    :crypto.hash(:sha256, [
      @identity_prefix,
      role,
      "\n",
      Enum.map(block_hashes, fn hash -> [Integer.to_string(byte_size(hash)), ":", hash] end)
    ])
  end

  @doc """
  Whether a message opens a turn.

  The literal predicate: a client-sent **user** message carrying anything that
  is not a `tool_result`. Loosening it to "not assistant" makes the corpus's
  `role: "system"` messages boundaries and moves the subagent from 1 turn to 3,
  which is wrong — a system reminder injected mid-history is not a human
  starting something.
  """
  @spec turn_boundary?(role :: String.t(), block_types :: [String.t()]) :: boolean()
  def turn_boundary?("user", block_types), do: Enum.any?(block_types, &(&1 != "tool_result"))
  def turn_boundary?(_role, _block_types), do: false

  # Auxiliary analysis is request-scoped, never inherited from a conversation.
  defp ensure_parent(%{request_class: class}) when class in ["utility", "compaction"], do: :ok

  # A parent found up the named chain: the named request, nearer, is the
  # one whose thread is continued; the ancestor is the one continued when
  # the named request sits in another session.
  defp ensure_parent(%{prefix_parent_id: parent_id, previous_response_named: named})
       when is_binary(parent_id) and is_binary(named) do
    with :ok <- ensure_accreted(named), do: ensure_accreted(parent_id)
  end

  defp ensure_parent(%{prefix_parent_id: parent_id}) when is_binary(parent_id),
    do: ensure_accreted(parent_id)

  defp ensure_parent(%{previous_response_bridge: parent_id}) when is_binary(parent_id),
    do: ensure_accreted(parent_id)

  # ADR-0282: a break root continues its reference's thread, so the reference
  # is ensured exactly as a prefix parent is.
  defp ensure_parent(request) do
    case thread_reference(request) do
      nil -> :ok
      reference_id -> ensure_accreted(reference_id)
    end
  end

  defp ensure_accreted(parent_id) do
    # On every request after the first the parent is already accreted, and
    # loading it would be thrown away by `Stored.accretable?/1`. Ask the cheap
    # question first.
    if parent_unaccreted?(parent_id) do
      case load_for_accretion(parent_id, body: :none) do
        nil -> :ok
        parent -> accrete_parent(parent, parent_id)
      end
    else
      :ok
    end
  end

  defp accrete_parent(parent, id) do
    case accrete_stored(parent, Sequence.input_blocks(id)) do
      {:snooze, _seconds} = snooze -> snooze
      _ -> :ok
    end
  end

  # The request a prefix break was diagnosed against: the most recent earlier
  # request on the same key and agent, chosen from settlement-written columns
  # only (`PrefixGraph.diagnose/1`), so the choice cannot depend on queue
  # order. A compaction replaced the history it would inherit, so it has none.
  defp thread_reference(%{prefix_parent_id: nil, prefix_break: break, thread_reference_id: id})
       when is_binary(id) and break != "compaction",
       do: id

  defp thread_reference(_request), do: nil

  defp parent_unaccreted?(parent_id) do
    Repo.exists?(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(parent_id) and is_nil(r.accreted_at)
    )
  end

  defp do_accrete(request, source, parent) do
    agent = ensure_agent(request)

    if unreadable?(request, source) or auxiliary_without_boundary?(request, source) do
      :skip
    else
      source = continued_source(request, source, parent)
      write_accretion(request, agent, parent, analysis_source(request, source))
    end
  end

  # A continuation of stored state carries only what it adds: the
  # provider holds the rest. Its thread follows the conversation a replaying
  # client would have sent — the parent's thread, the parent's reply, then
  # this request's own messages — so the parent's reply is placed between
  # the two. Positions continue the parent's thread. The reply is one
  # assistant message of the parent's visible output, where a replay of the
  # Responses wire would split it per output item, so its identity differs
  # from a replayed one's; a conversation that later switches to replaying
  # its history takes the content-keyed fallback walk once.
  #
  # A parent with no thread of its own has its input placed first, so the
  # turn it opened is not lost. For the conversation's first request,
  # classed a probe because no reply preceded it, that is exactly what a
  # replaying client's second request mints. For a later parent that was
  # not accreted (an interrupted or capped one-shot turn) the thread starts
  # there: the history before it is in the provider's state, not in any
  # request Ixway can read without walking further up the chain.
  defp continued_source(request, source, %{reply_of: parent_id} = parent) do
    base = parent.len || 0
    opening = if base == 0, do: opening_messages(parent_id), else: []

    (opening ++ List.wrap(reply_message(parent_id)))
    |> Stored.inherit_tools(request.captured)
    |> Kernel.++(walked_from(source, 0))
    |> Enum.with_index(base)
    |> Enum.map(fn {message, index} -> %{message | index: index} end)
    |> then(&{:stored, &1})
  end

  defp continued_source(_request, source, _parent), do: source

  # The parent's own messages, from its stored input blocks.
  defp opening_messages(parent_id) do
    parent_id
    |> Sequence.input_blocks()
    |> Enum.filter(&(&1.section == "messages"))
    |> Enum.group_by(& &1.message_index)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {index, blocks} -> stored_message(index, blocks) end)
  end

  # The parent's visible output as one assistant message: the reply the
  # provider carried forward. Hidden blocks (reasoning) are not part of it,
  # as they are not part of a replayed message's identity.
  defp reply_message(parent_id) do
    from(rb in RequestBlock,
      join: c in "content_blocks",
      on: c.hash == rb.block_hash,
      where: rb.gateway_request_id == ^parent_id and rb.direction == "output",
      where: rb.prefix_visible,
      order_by: rb.position,
      select: %{hash: rb.block_hash, block_type: c.block_type, prefix_visible: rb.prefix_visible}
    )
    |> Repo.all()
    |> case do
      [] ->
        nil

      blocks ->
        stored_message(0, Enum.map(blocks, &Map.put(&1, :role, "assistant")))
    end
  end

  defp auxiliary_without_boundary?(%{request_class: class}, source)
       when class in ["utility", "compaction"],
       do: not Enum.any?(walked_from(source, 0), & &1.boundary?)

  defp auxiliary_without_boundary?(_request, _source), do: false

  # A utility request often embeds a sliding transcript. Analyze only the
  # newest turn, not every historical turn in every one-shot (ADR-0188).
  defp analysis_source(%{request_class: class}, source) when class in ["utility", "compaction"] do
    messages = walked_from(source, 0)

    start =
      messages
      |> Enum.with_index()
      |> Enum.reduce(0, fn {m, i}, acc -> if m.boundary?, do: i, else: acc end)

    {:stored, Enum.drop(messages, start)}
  end

  defp analysis_source(_request, source), do: source

  # Where a thread's messages come from: the body, walked lazily — only the
  # suffix a verified prefix leaves is canonicalized and hashed — or the
  # stored blocks, already walked by settlement.
  defp body_source(body) do
    {provenance, messages} = thread_messages(body)
    {:body, provenance, messages}
  end

  defp message_count({:body, _provenance, messages}), do: length(messages)
  defp message_count({:stored, messages}), do: length(messages)

  defp walked_at({:body, _provenance, messages}, index),
    do: messages |> Enum.at(index) |> walk_message(index)

  defp walked_at({:stored, messages}, index), do: Enum.at(messages, index)

  defp walked_from({:body, _provenance, messages}, from),
    do: messages |> Enum.drop(from) |> walk_messages(from)

  defp walked_from({:stored, messages}, from), do: Enum.drop(messages, from)

  defp provenance({:body, provenance, _messages}), do: provenance
  defp provenance({:stored, _messages}), do: :client

  # The stored blocks as the walk `walk_message/2` would have produced, or
  # `:unavailable` when they cannot say what a message was. Tool halves are
  # attached only to the messages the thread path can mint, and those are
  # the only content read.
  #
  # No capture is required (ADR-0278). Block identities, roles and the
  # sequence's message count are stored whether or not content is, and they
  # are written before derivation is enqueued, so a request whose sequence
  # covers every message has a knowable thread with capture off.
  #
  # An auxiliary request still needs one. Its lane is not a conversation; it
  # exists only to be labeled from stored content (ADR-0188), so without a
  # capture there is nothing it could hold, and the ephemeral tier labels the
  # request instead.
  defp stored_source(%{in_thread: in_thread, captured: false}, _input, _parent)
       when in_thread != true,
       do: :unavailable

  defp stored_source(%{message_count: count} = request, input, parent)
       when is_integer(count) do
    by_index =
      input
      |> Enum.filter(&(&1.section == "messages"))
      |> Enum.group_by(& &1.message_index)

    if Enum.all?(0..(count - 1)//1, &Map.has_key?(by_index, &1)) do
      messages = for index <- 0..(count - 1)//1, do: stored_message(index, by_index[index])
      source = {:stored, messages}

      from = if thread_path(source, parent) == :suffix, do: parent.len, else: 0

      with {:ok, loaded} <- Stored.with_tools(messages, from, request.captured) do
        {:ok, {:stored, loaded}}
      end
    else
      :unavailable
    end
  end

  defp stored_source(_request, _input, _parent), do: :unavailable

  defp stored_message(index, [first | _rest] = blocks) do
    # As in `walk_message/2`: the hash took the role as sent, the identity and
    # the boundary take it defaulted. `content_blocks.role` is the role as
    # sent, since the role is in the block hash's preimage.
    role = first.role || "user"

    walked =
      Enum.map(blocks, fn block ->
        %{
          hash: block.hash,
          block_type: block.block_type,
          prefix_visible: block.prefix_visible,
          tool: nil
        }
      end)

    visible = for %{prefix_visible: true, hash: hash} <- walked, do: hash

    %{
      index: index,
      role: role,
      blocks: walked,
      identity: message_identity(role, visible),
      boundary?: turn_boundary?(role, Enum.map(walked, & &1.block_type))
    }
  end

  @doc """
  Where a thread comes from (ADR-0036). A body stating `messages` sent one;
  a legacy `/v1/completions` body states `prompt`, and reading that back is
  the difference between placing its spend and losing it — 805 requests on
  an early deployment accreted an empty thread and were marked done.

  A Responses body (Codex CLI) states neither: its whole conversation rides
  in `input`, and reading `body["messages"]` off one yields `[]` exactly as
  it did off a completions prompt (ADR-0075). The projection is
  `Ixway.Dialect.Responses.block_sections/1` — the same function
  `Blocks.walk/1` calls, not a second reading of the same wire.

  The clause order and the guards match `Blocks.walk/1`'s **exactly**, and
  that is the point of writing them out rather than simplifying: `input`
  first and unconditionally, `messages` by `is_map_key` rather than a nil
  test, `prompt` last. The two walkers must agree on which bodies are
  projections, or accretion writes message blocks for content settlement
  never hashed and the `message_blocks → content_blocks` foreign key refuses
  the insert.

  Public because the ephemeral extraction tier
  (`Ixway.Observe.Extract.Ephemeral`) reads the same thread out of bytes it
  never stores. A third reading of "what a body's thread is" is exactly the
  drift the `is_map_key` note above is about.
  """
  @spec thread_messages(body :: map()) :: {PromptThread.provenance(), [map()]}
  def thread_messages(%{"input" => input} = body) when is_list(input) or is_binary(input),
    do: {:client, body |> Responses.block_sections() |> Map.fetch!("messages")}

  # A Gemini body, through the projection `Blocks.walk_counted/1` walks, so
  # the two agree block for block (ADR-0294).
  def thread_messages(%{"contents" => contents} = body) when is_list(contents),
    do: body |> Gemini.block_sections() |> thread_messages()

  def thread_messages(body) when is_map_key(body, "messages"),
    do: {:client, body |> Map.get("messages") |> ToolOutcome.chat_messages()}

  def thread_messages(%{"prompt" => prompt}) when is_binary(prompt) or is_list(prompt),
    do: PromptThread.reconstruct(prompt)

  def thread_messages(_body), do: {:client, []}

  # A body we could not read is not a request with no messages, and the
  # difference is the whole of this guard. `load_for_accretion/1` LEFT JOINs
  # the capture, so an absent one decodes to `%{}` and yields zero messages —
  # indistinguishable below from a genuinely empty thread.
  #
  # Marking such a request accreted is permanent, since `Stored.accretable?/1`
  # requires a nil `accreted_at`; on an early deployment that stranded
  # 4,492 requests with an agent, an `accreted_at` and no thread, from reading
  # before the capture's transaction was visible. Skipping instead leaves the
  # request eligible for the next pass. A no-capture request reaches here
  # only when its stored blocks could not say what a message was either, and
  # staying un-accreted is then the honest state: no thread is knowable.
  defp unreadable?(%{raw_body: nil}, {:body, _provenance, []}), do: true
  defp unreadable?(_request, _source), do: false

  defp write_accretion(request, agent, parent, source) do
    {new_rows, thread} = absorb_messages(source, parent, agent, request)

    insert_messages(new_rows)
    write_thread(request.id, thread)

    # After the message insert, because tool_calls references the new rows.
    # Only new rows: a matched message's halves were absorbed when it was
    # first accreted, on whatever branch minted it.
    ToolCalls.absorb(new_rows, agent.id, request.derived_session_id)

    # Outputs (ADR-0067) ride the same hook: a call whose result just
    # arrived is complete, and its use replays in this same history, so
    # both halves are in hand exactly now.
    # An auxiliary snapshot may carry another actor's completed calls.
    # It can describe them, but cannot re-anchor that actor's output catalog.
    if request[:in_thread], do: Outputs.absorb(new_rows, request.derived_session_id)

    # The asserted agent graph, and the other end of the spawn edge
    # (ADR-0113). Both after the message insert, for the same reason
    # `ToolCalls.absorb/3` is: the child's opening message is what a verified
    # spawn matches against, and settling before it exists would hand the
    # child to the positional tier and record a guess as the answer.
    settle_graph(request)

    # Labeling follows traffic (ADR-0039): every turn this request added
    # content to re-schedules its label one idle window out, so a turn
    # spanning twenty requests still costs one label. Inside the accretion
    # transaction on purpose — a rolled-back accretion must not leave a job
    # pointing at a turn that does not exist.
    #
    # The no-loop rule needs no second query: extraction traffic is never
    # `in_thread` nor auxiliary, so `Stored.accretable?/1` refuses it and no turn
    # of it exists to reach here.
    Extract.schedule_turns(touched_turns(new_rows))

    # Fingerprinting follows the same trigger: same touched turns,
    # same debounce shape, its own queue and idle window. Gated inside on the
    # intel config, so an unconfigured node enqueues nothing.
    if request[:in_thread], do: Ixway.Intel.schedule_turns(touched_turns(new_rows))

    # And the session's own label, on ADR-0040's window rather than the turn
    # window (ADR-0041). Same debounce: every request pushes it out, so the
    # last one in a conversation leaves a job scheduled for the moment quiet
    # becomes settled. A session becoming labelable is caused by the *absence*
    # of requests, which fires no event of its own — this is what notices the
    # crossing without a sweep.
    Extract.schedule_session(request.derived_session_id)

    # The call tier, on both of its clocks (ADR-0070). A call whose *result*
    # half is in `new_rows` has settled — `is_error` is set and no later
    # request revises it — so the criteria that need no ranking go in now.
    Extract.schedule_calls(Enum.map(new_rows, & &1.id))

    # The ranking criterion cannot: each session's top N by attributed tokens
    # keeps moving while the session produces calls, and attribution has not
    # even run for *this* request yet — `Derive.perform/1` attributes after
    # it accretes. So it rides the session's settle window instead, where the
    # order is final.
    Extract.schedule_session_calls(request.derived_session_id)

    # ADR-0082: refreshes the External strategy's advisory verdict off-path,
    # only when this request settled through an intent configured for it.
    if request[:in_thread], do: Advisory.maybe_schedule(request)

    # ADR-0089: the same hook, the same queue, for the classifier's deferred
    # judge — again only when this request settled through an intent
    # configured for it, and again keyed by the client-asserted session id.
    if request[:in_thread], do: ClassifierAdvisory.maybe_schedule(request)

    mark_accreted(request.id, agent.id, thread)

    {:ok, length(new_rows)}
  end

  # Which walk a thread takes. One function, read both by `absorb_messages/4`
  # and by `stored_source/3` deciding which messages need their tool halves,
  # so the two cannot disagree about which messages may be minted.
  #
  # No inherited thread — a root, or a parent that accreted nothing — walks
  # everything. A replay that ends where the parent's thread ends takes the
  # suffix. Anything else is the fallback walk.
  defp thread_path(_source, parent) when is_nil(parent) or parent.len in [nil, 0], do: :root

  # A break root's reference proves nothing about blocks (ADR-0282), so the
  # tail check is not enough: a harness that rewrote its system message and
  # kept the tail would adopt the old system row. Every inherited identity
  # must match for the suffix; anything else is the content-keyed walk, which
  # reuses each message that matches wherever it now sits.
  defp thread_path(source, %{bridged: true} = parent) do
    replayed = source |> walked_from(0) |> Enum.take(parent.len) |> Enum.map(& &1.identity)

    if message_count(source) > parent.len and replayed == Enum.map(parent.rows, & &1.identity),
      do: :suffix,
      else: :fallback
  end

  # A continuation's messages all follow the parent's thread.
  defp thread_path(_source, %{reply_of: _parent_id}), do: :continuation

  defp thread_path(source, parent) do
    if message_count(source) > parent.len and boundary_intact?(source, parent),
      do: :suffix,
      else: :fallback
  end

  defp absorb_messages(source, parent, agent, request) do
    case thread_path(source, parent) do
      # There is no prefix to skip, and with an empty pool every message is
      # minted here, so the thread needs no rows (see the moduledoc).
      :root ->
        {new_rows, ids, boundary} = full_walk(source, %{}, agent, request)
        {new_rows, thread(nil, ids, boundary, nil)}

      :suffix ->
        absorb_suffix(source, parent, agent, request, parent.len)

      :continuation ->
        absorb_suffix(source, parent, agent, request, 0)

      # The replay does not end where the parent's thread ends: the client
      # edited, truncated, or regrouped its history. Staying correct costs
      # the full walk — but count it, because traffic that defeats the fast
      # path is quadratic again and should be visible, not inferred.
      :fallback ->
        :telemetry.execute(
          [:ixway, :observe, :accretion_fallback],
          %{count: 1},
          %{request_id: request.id}
        )

        pool = (parent[:rows] || thread_rows(parent.id)) |> Enum.group_by(& &1.identity)
        {new_rows, ids, boundary} = full_walk(source, pool, agent, request)
        {new_rows, thread(nil, ids, boundary, ids)}
    end
  end

  # What a request records of its thread. `rows` is the explicit list the
  # fallback walk writes to `request_messages`; nil means the thread is its
  # parent's (or nothing) plus the messages this request minted.
  defp thread(parent, ids, boundary, rows) do
    %{
      parent_id: parent && parent.id,
      len: if(parent, do: parent.len, else: 0) + length(ids),
      serving: boundary,
      tail: List.last(ids) || (parent && parent.tail),
      rows: rows
    }
  end

  # A verified prefix consumes the entire inherited pool positionally — each
  # replayed message claims exactly the row minted for it, in order, so after
  # the prefix the pool the full walk would hold is empty. That is why the
  # suffix absorbs against `%{}`, and why the two paths produce identical
  # rows: same new-row set, same thread, same turn assignment (the running
  # boundary is read off the inherited rows instead of rediscovered).
  defp absorb_suffix(source, parent, agent, request, from) do
    provenance = provenance(source)

    {new_rows, suffix, _pool, boundary} =
      source
      |> walked_from(from)
      |> Enum.reduce({[], [], %{}, parent.serving}, &absorb(&1, &2, agent, request, provenance))

    {Enum.reverse(new_rows), thread(parent, Enum.reverse(suffix), boundary, nil)}
  end

  defp full_walk(source, pool, agent, request) do
    provenance = provenance(source)

    {new_rows, thread, _pool, boundary} =
      source
      |> walked_from(0)
      |> Enum.reduce({[], [], pool, nil}, &absorb(&1, &2, agent, request, provenance))

    {Enum.reverse(new_rows), Enum.reverse(thread), boundary}
  end

  # The prefix edge proves the parent's visible *block* sequence is replayed;
  # adopting its thread is a *message*-level claim, so it is verified where
  # the two can part ways: the replayed message at the tail position must
  # hash to the tail row's identity. One message canonicalized instead of
  # the whole history.
  defp boundary_intact?(source, parent) do
    walked_at(source, parent.len - 1).identity == parent.tail_identity
  end

  # One pass, assigning each new row's turn as it is created: a boundary opens
  # its own turn, anything else joins the last boundary seen on this branch.
  # Measurably identical to walking each row to its nearest preceding boundary,
  # and it needs no predecessor column and no tree traversal.
  defp absorb(message, {new_rows, thread, pool, last_boundary}, agent, request, provenance) do
    case take(pool, message.identity) do
      {:ok, existing, pool} ->
        boundary = if existing.turn_boundary, do: existing.id, else: last_boundary
        {new_rows, [existing.id | thread], pool, boundary}

      :error ->
        id = Ecto.UUID.generate()

        row = %{
          id: id,
          agent_id: agent.id,
          identity: message.identity,
          role: message.role,
          seq: message.index,
          turn_id: if(message.boundary?, do: id, else: last_boundary),
          turn_boundary: message.boundary?,
          first_request_id: request.id,
          # A reconstructed thread is not an asserted one (ADR-0036), and a
          # reader summing the two as if they were the same fact is exactly
          # what the column exists to prevent. Recorded on the row that mints
          # the identity, like `first_request_id`.
          provenance: Atom.to_string(provenance),
          blocks: message.blocks,
          inserted_at: DateTime.utc_now()
        }

        boundary = if message.boundary?, do: id, else: last_boundary
        {[row | new_rows], [id | thread], pool, boundary}
    end
  end

  # The turns this request gave content to. Read off the *new* rows only: a
  # matched message contributed its content on the branch that minted it, and
  # its turn was scheduled then. `turn_id` is nil for a message that arrived
  # before any boundary — a leading system prompt — which belongs to no turn
  # and is nothing to label.
  defp touched_turns(new_rows) do
    for %{turn_id: turn_id} <- new_rows, not is_nil(turn_id), uniq: true, do: turn_id
  end

  # FIFO consumption: the Nth repeat of an identity claims the Nth stored row.
  # Untested by this corpus, which has no within-request duplicates — kept
  # because the reference implementation needed it.
  defp take(pool, identity) do
    case Map.get(pool, identity) do
      [head | rest] -> {:ok, head, Map.put(pool, identity, rest)}
      _empty -> :error
    end
  end

  @doc """
  Writes each request's whole thread as explicit rows and cuts it from its
  parent's.

  For ledger pruning: a thread that extends its parent's is read through the
  messages the parent minted, and a pruned parent's messages lose
  `first_request_id` with it. Materialized first, the retained request's
  thread no longer needs the request being deleted.
  """
  @spec materialize_threads(request_ids :: [Ecto.UUID.t()]) :: :ok
  def materialize_threads(request_ids) do
    Enum.each(request_ids, fn request_id ->
      ids = request_id |> thread_rows() |> Enum.map(& &1.id)
      write_thread(request_id, %{rows: ids})

      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
        set: [thread_parent_id: nil]
      )
    end)
  end

  # What the fast path needs of the parent's thread, and all it needs: its
  # length, the identity of its tail message and the boundary it ends in. Nil
  # when the parent never accreted — its thread is not knowable, and the
  # request is a root.
  defp thread_summary(%{request_class: class}) when class in ["utility", "compaction"], do: nil

  # A continuation priced against an ancestor up its named chain continues
  # the named request's thread, which already holds the turns in between,
  # when identity placed the two in one session.
  defp thread_summary(
         %{
           prefix_parent_id: parent_id,
           prefix_link: "previous_response",
           previous_response_named: named
         } = request
       )
       when is_binary(parent_id) and is_binary(named) do
    if same_session?(named, request.derived_session_id),
      do: continuation_summary(named),
      else: continuation_summary(parent_id)
  end

  # A continuation follows the parent's thread whether or not the
  # parent has one; with none, the parent's input is placed first.
  defp thread_summary(%{prefix_parent_id: parent_id, prefix_link: "previous_response"})
       when is_binary(parent_id),
       do: continuation_summary(parent_id)

  defp thread_summary(%{prefix_parent_id: parent_id}) when is_binary(parent_id),
    do: parent_summary(parent_id)

  # A continuation its named parent could not price (a model change, a
  # shrinking prompt) continues that parent's thread all the same, when
  # identity placed the two in one session.
  defp thread_summary(%{previous_response_bridge: parent_id} = request)
       when is_binary(parent_id) do
    if same_session?(parent_id, request.derived_session_id),
      do: continuation_summary(parent_id),
      else: reference_thread_summary(request)
  end

  defp thread_summary(request), do: reference_thread_summary(request)

  # ADR-0282: a request whose prefix broke — a toolset change, a rewritten
  # system message, a moved injection — still replays the conversation it was
  # diagnosed against. Identity already follows it across (`ContentBridge`);
  # without this, accretion minted the whole history again as a new thread in
  # the same agent, so every break copied every earlier turn.
  #
  # Only inside one session and one agent: a reference across an idle
  # boundary, or a sibling subagent's request, is not this conversation. The
  # inherited rows ride along, because the stricter path check and the
  # fallback walk both need them.
  defp reference_thread_summary(request) do
    with reference_id when is_binary(reference_id) <- thread_reference(request),
         %{} = summary <- reference_summary(reference_id, request) do
      Map.merge(summary, %{bridged: true, rows: thread_rows(reference_id)})
    else
      _none -> nil
    end
  end

  defp continuation_summary(parent_id) do
    parent_id
    |> parent_summary()
    |> Kernel.||(%{id: nil, len: 0, serving: nil, tail: nil, tail_identity: nil})
    |> Map.put(:reply_of, parent_id)
  end

  defp same_session?(request_id, session_id) do
    Repo.exists?(
      from r in "gateway_requests",
        where: r.id == type(^request_id, :binary_id),
        where: r.derived_session_id == type(^session_id, :binary_id)
    )
  end

  defp parent_summary(parent_id) do
    Repo.one(
      from r in "gateway_requests",
        left_join: m in Message,
        on: m.id == r.thread_tail_id,
        where: r.id == type(^parent_id, :binary_id) and r.in_thread and not is_nil(r.accreted_at),
        select: %{
          id: type(r.id, Ecto.UUID),
          len: r.thread_len,
          serving: type(r.serving_turn_id, Ecto.UUID),
          tail: type(r.thread_tail_id, Ecto.UUID),
          tail_identity: m.identity
        }
    )
  end

  defp reference_summary(reference_id, request) do
    Repo.one(
      from r in "gateway_requests",
        left_join: m in Message,
        on: m.id == r.thread_tail_id,
        where:
          r.id == type(^reference_id, :binary_id) and r.in_thread and not is_nil(r.accreted_at),
        where: r.derived_session_id == type(^request.derived_session_id, :binary_id),
        where: ^same_agent(request[:agent_id]),
        select: %{
          id: type(r.id, Ecto.UUID),
          len: r.thread_len,
          serving: type(r.serving_turn_id, Ecto.UUID),
          tail: type(r.thread_tail_id, Ecto.UUID),
          tail_identity: m.identity
        }
    )
  end

  defp same_agent(nil), do: dynamic([r], is_nil(r.agent_id))
  defp same_agent(agent_id), do: dynamic([r], r.agent_id == ^agent_id)

  @doc """
  A request's thread, in order: the parent's — not its agent's rows; on a
  tree those differ, and an agent's rows include branches this request never
  saw — reconstructed as the moduledoc describes. Only the fallback walk
  needs it whole.
  """
  @spec thread_rows(request_id :: Ecto.UUID.t()) :: [
          %{id: Ecto.UUID.t(), identity: binary(), turn_boundary: boolean()}
        ]
  def thread_rows(request_id) do
    %{rows: chain} =
      Repo.query!(
        """
        WITH RECURSIVE chain(id, parent, depth) AS (
          SELECT id, thread_parent_id, 0 FROM gateway_requests WHERE id = $1
          UNION ALL
          SELECT g.id, g.thread_parent_id, c.depth + 1
          FROM gateway_requests g JOIN chain c ON g.id = c.parent
        )
        SELECT id FROM chain ORDER BY depth DESC
        """,
        [Ecto.UUID.dump!(request_id)]
      )

    [top | below] = Enum.map(chain, fn [id] -> Ecto.UUID.load!(id) end)

    case explicit_thread(top) do
      [] -> minted_by([top | below])
      rows -> rows ++ minted_by(below)
    end
  end

  defp explicit_thread(request_id) do
    Repo.all(
      from rm in RequestMessage,
        join: m in Message,
        on: m.id == rm.message_id,
        where: rm.gateway_request_id == ^request_id,
        order_by: rm.position,
        select: %{id: m.id, identity: m.identity, turn_boundary: m.turn_boundary}
    )
  end

  # The messages each request minted — its whole contribution to a thread
  # that extends its parent's — in chain order, then walk order.
  defp minted_by([]), do: []

  defp minted_by(request_ids) do
    minted =
      Repo.all(
        from m in Message,
          where: m.first_request_id in ^request_ids,
          order_by: m.seq,
          select: %{
            id: m.id,
            identity: m.identity,
            turn_boundary: m.turn_boundary,
            request_id: m.first_request_id
          }
      )
      |> Enum.group_by(& &1.request_id, &Map.delete(&1, :request_id))

    Enum.flat_map(request_ids, &Map.get(minted, &1, []))
  end

  defp walk_messages(messages, offset) do
    messages
    |> Enum.with_index(offset)
    |> Enum.map(fn {message, index} -> walk_message(message, index) end)
  end

  defp walk_message(message, index) do
    # The block hash takes the role as sent — nil stays nil, the hash
    # encoding predates the default — while the identity and the boundary
    # rule use the defaulted role. Byte-compatibility with rows already
    # accreted forbids "cleaning this up".
    raw_role = Map.get(message, "role")
    role = raw_role || "user"

    blocks =
      message
      |> Map.get("content")
      |> Blocks.lift_content()
      |> Enum.map(fn raw ->
        {block_type, canonical} = Blocks.canonicalize(raw)

        %{
          hash: Blocks.hash(:messages, raw_role, canonical),
          block_type: block_type,
          prefix_visible: block_type not in ~w(thinking redacted_thinking),
          # Tool halves are read here — the only moment the bytes are
          # certainly in hand — and absorbed only if this message becomes a
          # new row. Canonical form, as settlement reads it, so a call's
          # digests do not depend on whether a capture or the stored
          # metadata answered it.
          tool: Blocks.tool_half(block_type, canonical, raw)
        }
      end)

    visible = for %{prefix_visible: true, hash: hash} <- blocks, do: hash

    %{
      index: index,
      role: role,
      blocks: blocks,
      identity: message_identity(role, visible),
      boundary?: turn_boundary?(role, Enum.map(blocks, & &1.block_type))
    }
  end

  # The session/key index treats NULL keys as equal, including the main loop.
  # Return the persisted id on conflict so subsequent messages keep their lane.
  defp ensure_agent(request) do
    key = analysis_agent_key(request)
    now = DateTime.utc_now()

    agent = %{
      id: Ecto.UUID.generate(),
      session_id: request.derived_session_id,
      agent_key: key,
      kind: analysis_agent_kind(request, key),
      parent_agent_key: if(request[:in_thread], do: request[:parent_agent_id]),
      first_seen_at: request.requested_at,
      last_seen_at: request[:completed_at] || request.requested_at,
      inserted_at: now,
      updated_at: now
    }

    # Derivation can arrive out of order. Widen the span through completion
    # and keep the first asserted parent, even if it arrived on a later turn.
    # Agents.reconcile/1 owns kind promotion after the thread is written.
    {1, [persisted]} =
      Repo.insert_all(Agent, [agent],
        conflict_target: [:session_id, :agent_key],
        on_conflict:
          from(a in Agent,
            update: [
              set: [
                first_seen_at: fragment("LEAST(?, EXCLUDED.first_seen_at)", a.first_seen_at),
                last_seen_at: fragment("GREATEST(?, EXCLUDED.last_seen_at)", a.last_seen_at),
                parent_agent_key:
                  fragment("COALESCE(?, EXCLUDED.parent_agent_key)", a.parent_agent_key),
                updated_at: fragment("EXCLUDED.updated_at")
              ]
            ]
          ),
        returning: [:id]
      )

    persisted
  end

  defp analysis_agent_key(%{request_class: class, id: id})
       when class in ["utility", "compaction"],
       do: "ixway-analysis:" <> id

  defp analysis_agent_key(request), do: request[:agent_id]

  defp analysis_agent_kind(%{request_class: class}, _key) when class in ["utility", "compaction"],
    do: class

  defp analysis_agent_kind(_request, key), do: if(key, do: "subagent", else: "main")

  # A request asserting no agent identity cannot have changed the graph — which
  # is every Anthropic main-loop turn — so it pays neither query. A request that
  # does asserts one of the two ends of an edge: `reconcile/1` resolves parents
  # and roots, and `link_spawns/1` runs because a *subagent* has just appeared
  # or extended its thread. Absorption already links when the call half
  # arrives; without this the child half never triggered it, and a subagent
  # whose parent's call was absorbed first was left unlinked forever.
  defp settle_graph(request) do
    if request[:in_thread] and (request[:agent_id] || request[:parent_agent_id]) do
      Agents.reconcile(request.derived_session_id)
      ToolCalls.link_spawns(request.derived_session_id)
      InvocationAttribution.inherit(request.derived_session_id)
    end

    :ok
  end

  defp insert_messages([]), do: :ok

  defp insert_messages(rows) do
    Repo.insert_all(Message, Enum.map(rows, &Map.drop(&1, [:blocks])))

    block_rows =
      for row <- rows,
          {block, position} <- Enum.with_index(row.blocks) do
        %{
          message_id: row.id,
          position: position,
          block_hash: block.hash,
          prefix_visible: block.prefix_visible
        }
      end

    Repo.insert_all(MessageBlock, block_rows)
    :ok
  end

  # Only an explicit thread has rows (see the moduledoc). An accreted request
  # is skipped and a reset cascades the rows away, so there is nothing of this
  # request's to delete first. Chunked: three parameters a row, and Postgres
  # caps a statement at 65,535.
  defp write_thread(_request_id, %{rows: nil}), do: :ok

  defp write_thread(request_id, %{rows: message_ids}) do
    message_ids
    |> Enum.with_index()
    |> Enum.map(fn {message_id, position} ->
      %{gateway_request_id: request_id, position: position, message_id: message_id}
    end)
    |> Enum.chunk_every(10_000)
    |> Enum.each(&Repo.insert_all(RequestMessage, &1))
  end

  defp mark_accreted(request_id, agent_id, thread) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
      set: [
        derived_agent_id: Ecto.UUID.dump!(agent_id),
        accreted_at: DateTime.utc_now(),
        thread_parent_id: dump(thread.parent_id),
        thread_len: thread.len,
        serving_turn_id: dump(thread.serving),
        thread_tail_id: dump(thread.tail)
      ]
    )
  end

  defp dump(nil), do: nil
  defp dump(id), do: Ecto.UUID.dump!(id)

  @doc "Loads a request and optional capture for derivation or parent accretion."
  @spec load_for_accretion(request_id :: Ecto.UUID.t(), opts :: keyword()) :: map() | nil
  defdelegate load_for_accretion(request_id, opts \\ []), to: Stored
end
