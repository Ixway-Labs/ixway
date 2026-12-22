defmodule Ixway.Observe.Derive do
  @moduledoc """
  Resolves one request's place in the prefix graph, off the settlement path.

  ## Why this is an Oban job and not more pipeline work

  Block walking happens at settlement, because the bytes are in hand and the
  result is needed synchronously to keep the candidate scan order-independent.
  Prefix resolution is different in every relevant way: it *reads other
  requests*, it can fail transiently, and it is worth retrying. Putting a
  read-then-write behind the chain-serialized writer would block the one
  process that must never queue.

  It is also the seam the rest of derivation attaches to. Classification,
  identity reconciliation, accretion, attribution, and the session's running
  total all need the same thing — a durable, retryable, per-request unit of
  work that can be replayed over history — and `mix ixway.reingest` is
  nothing more than enqueuing this over a range. (The tree itself is computed
  on read now; see `Ixway.Observe.Sessions.tree/1`.)

  ## Idempotence is the whole contract

  Every write here is an update to columns this job owns, computed from inputs
  it does not. Running it twice produces the same row; running it over a
  million historical rows is a re-derivation rather than a duplication. That is
  what makes a parser bug a re-run instead of permanent data loss, and
  it is why `unique` below is a *deduplication* of pending work rather than a
  correctness guard.

  ## Derivation versions

  `derive_version/0` is what `mix ixway.reingest --stale` compares against:
  a row derived under an older version is stale, not merely older, because
  the current code would give it a different answer.

  | Version | What changed | Reading a row derived under the previous one |
  |---|---|---|
  | 2 | The repeat rule; output rows stopped inheriting the input basis; the output budget stopped leaking when a response had thinking or visible blocks but not both | Wrong attributions |
  | 3 | The priced waste columns (`Ixway.Observe.Waste`) | NULL waste, which reads as "no waste measured" rather than "none happened" |
  | 4 | Three attribution splits (`Ixway.Observe.Attribute`): an unreported thinking split is estimated rather than pinned at an invented `usage_exact` zero; a chained span's write segment and fresh tail pin where the arithmetic closes (`cache_zone_exact`); images with sniffed dimensions pin at the patch formula (`image_formula`) | Span sums correct, the splits inside them wrong |
  | 5 | The cache-truth columns (`Ixway.Observe.CacheTruth`) | NULL, which the audit reads as "not yet classified", not as a class |
  | 6 | ADR-0071: apportionment weighs a block by estimated tokens rather than raw character length, and by a locally-counted `token_len` where one exists. Also fixes an image without sniffed dimensions taking ~166x a text block's share, its `char_len` being its base64 payload | Span sums correct, the splits inside them wrong |
  | 7 | ADR-0115: an interrupted request whose discarded output count never arrived derives `interrupted_output_tokens` as NULL rather than 0, and `waste_unpriced` as true | An interruption that wasted nothing, which is the defect |
  | 8 | Provider cache accounting: cache truth reads implicit (OpenAI-style, `req_llm`-translated) caches and an undifferentiated `cache_write_tokens`; waste prices that write tier | A hit or miss claimed from usage that cannot establish one |
  | 9 | Cache truth's TTL gap runs from the predecessor's request start, not its completion (Anthropic's lifetime is measured from the request that reads or writes the entry); a predecessor that wrote no tier no longer assumes 5 minutes, and between 5 minutes and an hour is `unknown` / `ttl_tier_unknown` | A long response followed by a late turn labelled `prefix_change` when it was a `ttl_expiry`; read-only predecessors judged against an assumed tier |
  | 10 | Cache truth's TTL tier reads the predecessor's *requested* `cache_control` TTL first and the reported write tiers second; mixed 5m+1h requests and requested/reported conflicts are recorded (`ttl_source`, `ttl_mixed`, `ttl_conflict`) | A read-only predecessor's tier `unknown`, or a call resting on a reported tier the request never asked for |
  | 11 | Waste attribution sums marginal bands and sampling iterations for each billed meter and preserves incomplete costs | Derived waste money can reflect only the final line of a repeated meter |
  | 12 | A stored-state Responses continuation smaller than the request it names is measured against the nearest ancestor up its `previous_response_id` chain that it covers, unless its cache reads show that ancestor's prompt no longer leads its own; one still charged its whole prompt (a forked subagent's included) spreads that charge over the stored chain's messages and replies (`Ixway.Observe.PrefixGraph`). A stored-state request naming another agent's response joins that response's session (`response_bridged`), not its thread. `--stale` only re-derives: `item_reference` threading and attribution for rows settled before `item_reference_id` and `served_item_ids` were recorded need `--rewalk` | Such a continuation charged its whole prompt again, or its whole-prompt charge sitting on its new input alone; such a subagent in a session of its own |

  ## Ordering

  Deliberately not serialized. The candidate scan reads only columns written at
  settlement — `first_block_hash`, `total_input_tokens` — so a request is a
  usable parent the moment its ledger row exists. Deriving out of order cannot
  silently select a shallower ancestor, which is the failure this design exists
  to prevent: block sequences nest transitively, so a shallower ancestor is a
  perfectly *valid* strict prefix and nothing downstream would complain while
  every delta inflated.

  ## One read, one write (ADR-0145)

  A job reads a request's input blocks once, for the prefix graph,
  attribution and cache truth alike, and after accretion loads the request
  and its prefix parent once. Its findings — attribution, waste, cache truth
  — are written in one update, inside the transaction that holds the
  attribution rows and the session total. Each step used to load its own
  copy and write its own update, and every one of those updates was non-HOT:
  a new tuple and an entry in every index of the widest row in the database.
  Identity and accretion still write their own, because other jobs read what
  they commit.

  The same logical input rules out content bridging for a prompt with no
  assistant message: there is no replayed reply to match against history.
  """

  use Oban.Worker,
    queue: :derive,
    max_attempts: 5,
    unique: [period: 60, states: :incomplete]

  import Ecto.Query

  alias Ixway.Observe.{
    Accretion,
    Attribute,
    CacheTruth,
    ContentBlock,
    ContentBridge,
    DeriveClaim,
    DeriveInputReader,
    Identity,
    PrefixGraph,
    RequestBlock,
    ShapeSavings,
    Tree,
    Waste
  }

  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.Extract.Ephemeral
  alias Ixway.Observe.Routing.Escalation.Worker, as: EscalationWorker

  alias Ixway.{Metrics, Repo}

  @derive_version 12
  @first_cache_truth_version 5

  @doc "Bump when a change would give an already-derived row a different answer."
  @spec derive_version() :: pos_integer()
  def derive_version, do: @derive_version

  @doc "Schedules a fresh derivation even if ordinary settlement work already completed."
  @spec enqueue(request_id :: binary()) :: :ok
  def enqueue(request_id) do
    %{"request_id" => normalize(request_id)}
    |> new()
    |> Oban.insert()

    :ok
  end

  @doc """
  Schedules derivation for a whole commit batch in one statement.

  `Oban.insert_all/2` skips the `unique` check, which is safe here: the
  single writer only enqueues for rows that actually inserted (idempotent
  duplicates never reach this), and the job itself is idempotent by design —
  the `unique` option above is a deduplication of pending work, not a
  correctness guard (see the moduledoc). What the batch form saves is the
  advisory-lock transaction the per-insert unique check costs.
  """
  @spec enqueue_all(request_ids :: [binary()]) :: :ok
  def enqueue_all(request_ids), do: enqueue_all(request_ids, :reingest)

  @doc "Records whether each queued request came from live settlement or reingestion."
  @spec enqueue_all(request_ids :: [binary()], source :: :settlement | :reingest) :: :ok
  def enqueue_all([], _source), do: :ok

  def enqueue_all(request_ids, source) when source in [:settlement, :reingest] do
    request_ids
    |> Enum.map(&new(%{"request_id" => normalize(&1), "source" => to_string(source)}))
    |> Oban.insert_all()

    :ok
  end

  @doc false
  @spec settlement_job(id :: binary()) :: Ecto.Changeset.t()
  def settlement_job(id), do: new(%{"request_id" => normalize(id), "source" => "settlement"})

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"request_id" => request_id} = args}) do
    source = if args["source"] == "settlement", do: :settlement, else: :reingest
    derive(request_id, source)
  end

  defp derive(request_id, source) do
    case load(request_id) do
      nil ->
        # The row was deleted between enqueue and execution — retention, or a
        # test sandbox. Not an error worth retrying.
        :ok

      %{inline_derive_version: @derive_version} when source in [:settlement, :dependency] ->
        :ok

      %{in_thread: true} = request when source in [:settlement, :reingest] ->
        DeriveClaim.run(request_id, fn -> derive_request(request, source) end)

      request ->
        derive_request(request, source)
    end
  end

  defp derive_request(%{id: request_id} = request, source) do
    # A continuation's named parent, asked first: one indexed probe, and the
    # only answer that can make this job wait. A request with no
    # usage has no place in the graph and nothing to wait for.
    named =
      if PrefixGraph.eligible?(request), do: PrefixGraph.response_parent(request), else: :none

    with :ok <- await_named_parent(request, named) do
      derive_request(Map.put(request, :named_parent, named), request_id, source)
    end
  end

  defp derive_request(request, request_id, source) do
    # Read once, for every step that reads it: the prefix graph hashes its
    # visible part, and attribution and cache truth walk all of it. Each
    # used to read its own copy (ADR-0145).
    input = timed("input", fn -> stored_blocks(request_id, "input") end)
    {edge, bridge} = timed("predecessor_lookup", fn -> predecessor(request, input) end)
    # The request a continuation named but could not be priced against:
    # its thread and session, or only its session (another agent's
    # response, or a referenced item). See `Ixway.Observe.PrefixGraph`.
    response_bridge = edge.detail["previous_response_bridge"] || edge.detail["session_bridge"]
    # A parent found up the named chain: the named request's thread is the
    # one continued, so it is derived first, as a bridge's is. Never fed to
    # identity, which inherits through the parent already.
    named_via = edge.detail["previous_response_via"] |> List.wrap() |> List.last()

    # Identity and accretion read the parent's derived session and thread.
    # Candidate discovery reads settlement evidence, so recursively running
    # an earlier request here keeps the result independent of queue order.
    with :ok <-
           timed("predecessor_ready", fn ->
             prepare_predecessors(request, edge, bridge, response_bridge || named_via)
           end) do
      {result, identity} =
        timed("identity", fn ->
          resolved =
            request
            |> Map.put(:prefix_parent_id, edge.parent_id)
            |> Map.put(:content_bridge, bridge)
            |> Map.put(:response_bridge, response_bridge)
            |> Identity.resolve()

          {commit_identity(request, edge, resolved, source), resolved}
        end)

      case result do
        :already_derived -> :ok
        {:ok, derived_at} -> finish_request(request, identity, input, source, derived_at)
      end
    end
  end

  defp predecessor(request, input) do
    edge =
      request
      |> Map.put(
        :visible_sequence,
        for(%{prefix_visible: true, hash: hash} <- input, do: hash)
      )
      |> PrefixGraph.resolve()

    {edge, content_bridge(request, edge.parent_id, input)}
  end

  # A continuation names its parent's response, so the parent completed
  # before the child was sent, and on one node its row is written first. A
  # parent settled by another node, or still behind the writer, can land a
  # moment after the child. Within this grace of the child's own settlement
  # the job waits rather than recording a root nothing would revisit; past
  # it, `unresolved` is the answer, and a re-derive would link it.
  # Asked before anything else is read, so a wait costs one indexed probe;
  # an id Ixway never relayed waits a handful of times, then settles.
  @named_parent_grace_seconds 30
  @named_parent_snooze_seconds 5

  defp await_named_parent(request, :unresolved) do
    settled_at = request[:completed_at] || request.requested_at

    if DateTime.diff(DateTime.utc_now(), settled_at) < @named_parent_grace_seconds,
      do: {:snooze, @named_parent_snooze_seconds},
      else: :ok
  end

  defp await_named_parent(_request, _named), do: :ok

  defp prepare_predecessors(request, edge, bridge, response_bridge) do
    with :ok <- ensure_derived(edge.parent_id),
         :ok <- ensure_bridge(bridge),
         :ok <- ensure_derived(response_bridge),
         do: ensure_break_reference(request, edge)
  end

  defp finish_request(%{id: request_id} = request, identity, input, source, derived_at) do
    timed("followup_schedule", fn ->
      # These workers account for interrupted and uncaptured requests too.
      EscalationWorker.maybe_schedule(request)
      Ixway.Routing.Intelligence.Worker.maybe_schedule(request)
      Ephemeral.schedule_derived_session(request_id, identity.session_id)
    end)

    # Attribution and waste require the stored accretion. A snooze leaves
    # identity committed but no completion witness, so the retry still runs.
    case timed("accretion", fn -> accrete(request_id, input) end) do
      {:snooze, seconds} ->
        {:snooze, seconds}

      _accreted_or_skipped ->
        timed("followup_anchor", fn ->
          Ephemeral.anchor_turn(request_id)
          Ephemeral.pin_request_calls(request_id)
        end)

        finish_derivation(request_id, identity.session_id, input, source, derived_at)
    end
  end

  defp finish_derivation(request_id, session_id, input, source, derived_at) do
    result =
      timed("findings", fn ->
        record_findings(request_id, session_id, input, source, derived_at)
      end)

    case result do
      {:ok, shape_outcome} ->
        # Provider token counting runs outside the findings transaction.
        if shape_outcome == "shaped", do: ShapeSavings.compute(request_id)

        announce(request_id, session_id)
        :ok

      :missing ->
        :ok

      :superseded ->
        {:snooze, 1}
    end
  end

  # The session-membership write and the counters that describe it, in one
  # transaction. `sessions.request_count` moves by guarded increment now —
  # the recount this replaced was a correlated COUNT(*) over the whole
  # session on every derive — and the guard is the membership
  # transition itself, observed under a row lock so a concurrent or retried
  # derive of the same request cannot count it twice, and a crash between
  # assignment and increment cannot strand one without the other.
  defp commit_identity(request, edge, identity, source) do
    {:ok, result} =
      Repo.transaction(fn ->
        Repo.commit_without_flush!()

        case lock_derivation(request.id) do
          nil ->
            :already_derived

          {@derive_version, _stamp, _prior} when source in [:settlement, :dependency] ->
            # An inline run can finish while this worker resolves the graph.
            :already_derived

          {_version, prior_stamp, prior_session} ->
            derived_at = next_derived_at(prior_stamp)
            write(request.id, edge, identity, derived_at)
            touch_session(identity.session_id, prior_session, request.requested_at)
            reconcile_moved(prior_session, identity.session_id)
            {:ok, derived_at}
        end
      end)

    result
  end

  defp lock_derivation(request_id) do
    Repo.one(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(request_id),
        lock: "FOR NO KEY UPDATE",
        select: {
          r.inline_derive_version,
          type(r.derived_at, :utc_datetime_usec),
          type(r.derived_session_id, Ecto.UUID)
        }
    )
  end

  defp next_derived_at(nil), do: DateTime.utc_now()

  defp next_derived_at(prior) do
    now = DateTime.utc_now()
    if DateTime.compare(now, prior) == :gt, do: now, else: DateTime.add(prior, 1, :microsecond)
  end

  defp touch_session(nil, _prior, _at), do: :ok

  defp touch_session(session_id, prior, at) do
    count = if session_id == prior, do: :keep, else: :increment
    Identity.touch(session_id, at, count: count)
  end

  # A request that changes sessions on re-derivation — a derive-version
  # repair that moved a prefix edge — leaves both sides wrong in ways an
  # increment cannot express: the vacated session still counts it, and the
  # request's previously-attributed tokens now belong to the new session's
  # total. Rare, so both sides take the exact O(session) recount, inside the
  # same transaction as the move so a crash cannot leave the move counted
  # and the recount lost.
  defp reconcile_moved(nil, _new_session_id), do: :ok
  defp reconcile_moved(prior, prior), do: :ok

  defp reconcile_moved(prior, new_session_id) do
    Identity.recount(prior)
    Tree.record_total(prior)
    if new_session_id, do: Tree.record_total(new_session_id)
    :ok
  end

  @doc "The topic carrying derivation-complete announcements."
  @spec topic() :: String.t()
  def topic, do: "observe:derived"

  # Settlement and derivation are separate events, and only the first had a
  # broadcast. A page showing derived state — a request's prefix edge, a
  # session's thread — had no way to learn that the state it rendered as
  # absent has since arrived, so it showed a permanent "not derived yet" until
  # someone reloaded.
  #
  # Off the hot path by construction: this runs in an Oban worker, long after
  # the response went out.
  defp announce(request_id, session_id) do
    Phoenix.PubSub.broadcast(
      Ixway.PubSub,
      topic(),
      {:derived, %{request_id: request_id, session_id: session_id}}
    )
  end

  # Only asked when the prefix graph found nothing: a request that extends a
  # parent already has the stronger evidence, and looking for a weaker one
  # would only offer a way to disagree with it.
  defp content_bridge(_request, parent_id, _input) when is_binary(parent_id), do: nil

  defp content_bridge(request, _no_parent, input) do
    # A bridge needs a replayed assistant reply. The logical input was already
    # read above; a user-only prompt cannot match the historical output join.
    if Enum.any?(input, &match?(%{section: "messages", role: "assistant"}, &1)),
      do: ContentBridge.find(request)
  end

  # Recursion terminates because both graphs are acyclic by construction: a
  # prefix parent is always strictly earlier and strictly shorter than its
  # child, and a content-bridge parent is strictly earlier in time.
  defp ensure_bridge(nil), do: :ok
  defp ensure_bridge(bridge), do: ensure_derived(bridge.parent_id)

  defp ensure_break_reference(request, %{parent_id: nil, detail: detail}),
    do: ensure_reference(request, detail["reference_id"])

  defp ensure_break_reference(_request, _edge), do: :ok

  defp ensure_reference(%{in_thread: true}, reference_id) when is_binary(reference_id) do
    if Repo.exists?(
         from r in "gateway_requests",
           where: r.id == type(^reference_id, :binary_id) and r.in_thread
       ),
       do: ensure_derived(reference_id),
       else: :ok
  end

  defp ensure_reference(_request, _reference_id), do: :ok

  defp ensure_derived(nil), do: :ok

  defp ensure_derived(parent_id) do
    if unfinished?(parent_id) do
      DeriveClaim.run(parent_id, fn -> derive_if_unfinished(parent_id) end)
    else
      :ok
    end
  end

  defp derive_if_unfinished(parent_id) do
    if unfinished?(parent_id), do: derive(parent_id, :dependency), else: :ok
  end

  defp unfinished?(parent_id) do
    # Older ordinary jobs only stamped identity. Cache truth is written
    # with the findings and always has a class, even for unattributed work.
    Repo.exists?(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(parent_id),
        where:
          is_nil(r.derived_at) or r.inline_derive_version <= 0 or
            (r.derive_version >= @first_cache_truth_version and is_nil(r.cache_miss_class))
    )
  end

  # The findings — attribution, waste and cache truth — and the session total
  # that summarizes attribution, in one transaction and one update of the
  # ledger row (ADR-0145). Each used to write its own non-HOT update, a new
  # tuple and an entry in every one of the row's ~30 indexes.
  #
  # Order is still load-bearing. Attribution's budget is the prefix edge and
  # its agent comes from accretion. Waste is priced from what attribution did
  # *not* claim, so it reads the rows attribution just wrote — inside this
  # transaction — and never a prompt priced whole as replay. Cache truth
  # reads the edge and the agent, and its columns are nobody else's input.
  #
  # The session total moves by exactly this request's attributed delta — the
  # full amount on a first derive, zero on a re-derive — instead of
  # re-aggregating every attribution row in the session (`Tree.record_total/1`
  # stays the whole-session reconciler). The transaction keeps "exactly" true
  # under Oban retries: a crash anywhere in it rolls the rows, the columns and
  # the total back together.
  defp record_findings(request_id, session_id, input, source, derived_at) do
    {:ok, result} =
      Repo.transaction(fn ->
        case load_locked_findings(request_id) do
          %{inline_derive_version: version, derived_at: ^derived_at, session_id: ^session_id} =
              request
          when version == -@derive_version ->
            Repo.commit_without_flush!()
            output = stored_blocks(request_id, "output")
            request = Map.merge(request, %{blocks: input, response_blocks: output})
            write_findings(request, session_id, source)

          nil ->
            :missing

          _new_identity_or_reset ->
            :superseded
        end
      end)

    result
  end

  defp write_findings(request, session_id, source) do
    {attribution, delta} = request |> attribution_input() |> Attribute.attribute_with_delta()

    attributed =
      case attribution do
        {:ok, _rows, columns} -> columns
        {:skip, columns} -> columns
      end

    # A negative marker means identity committed while findings are pending.
    # Reset and rewalk use zero to revoke that worker's claim. Only a
    # completed inline run without an external shaping phase can satisfy
    # the ordinary queued job.
    version = if source == :dependency and request.shape_outcome != "shaped", do: @derive_version
    fields = attributed ++ Waste.fields(request) ++ CacheTruth.fields(request, request.blocks)

    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request.id)),
      set: [{:inline_derive_version, version} | fields]
    )

    if session_id, do: Tree.shift_total(session_id, delta)
    {:ok, request.shape_outcome}
  end

  # A continuation linked by `previous_response_id` is budgeted at the
  # same delta a replaying client's turn would be: the parent's reply and
  # the new input. Its own blocks hold only the new input, so the parent's
  # visible output — the reply the provider carried forward, which a replay
  # would have resent and hashed identically — joins the span ahead of
  # them, and none of the child's blocks is inherited. A parent found
  # further up the named chain (`"previous_response_via"`) adds the turns in
  # between: each one's new messages and its reply. Attribution only:
  # cache truth and waste read the request's own blocks.
  defp attribution_input(
         %{
           prefix_link: "previous_response",
           prefix_parent_id: parent,
           prefix_break_detail: detail
         } =
           request
       )
       when is_binary(parent) do
    via = (is_map(detail) && detail["previous_response_via"]) || []
    %{request | blocks: replayed_span(parent, via) ++ request.blocks, parent_visible_count: 0}
  end

  # A bridged continuation is charged its whole prompt, and its own blocks
  # are only its new input: spread over them alone, the stored history's
  # cost read as whatever that input was. The provider re-read the chain it
  # continues, so the charge spreads over that chain's messages and
  # replies first, as a replaying client's root spreads it over its
  # replayed history. The budget, and so every total, is unchanged. Only
  # the whole-prompt basis: a utility call's repeat rule and a
  # compaction's summary keep their own blocks.
  defp attribution_input(
         %{prefix_parent_id: nil, prefix_break_detail: %{"previous_response_history" => [_ | _]}} =
           request
       ) do
    case Attribute.budget_for(request) do
      {:full, _total} ->
        [first | rest] = request.prefix_break_detail["previous_response_history"]
        %{request | blocks: replayed_span(first, rest, :with_input) ++ request.blocks}

      _other ->
        request
    end
  end

  # A replay that resent its parent's reply as `item_reference`s carries
  # the reply's tokens in its delta, as a replay does, but not its blocks:
  # only the references, each a few bytes. The parent's visible output joins
  # the span, so the delta lands on the reply as it would on a replayed one,
  # less any block the request did resend in full (a tool call it replays
  # beside a referenced reasoning item).
  defp attribution_input(
         %{prefix_link: "content", reply_by_reference: true, prefix_parent_id: parent} = request
       )
       when is_binary(parent) do
    carried = MapSet.new(request.blocks, & &1.hash)

    reply =
      for %{prefix_visible: true, hash: hash} = block <- stored_blocks(parent, "output"),
          not MapSet.member?(carried, hash),
          do: block

    %{request | blocks: request.blocks ++ reply}
  end

  defp attribution_input(request), do: request

  # The visible blocks a stored chain carried between `from` and the child,
  # in conversation order: `from`'s own messages when asked, its reply, then
  # for each later request its new messages and its reply. Messages only: a
  # request's instructions and tools are not carried forward, the child
  # states its own.
  #
  # Reasoning output is kept only on the nearest request. A walk or a
  # whole-prompt spread happens because the chain's earlier reasoning was
  # dropped (a new user turn before gpt-5.6, a model change, truncation),
  # so it gets no share; the nearest request's reasoning is what a direct
  # link has always carried.
  defp replayed_span(from, later, input \\ :reply_only) do
    ids = [from | later]
    nearest = List.last(ids)
    inputs = Sequence.input_blocks_many(if input == :with_input, do: ids, else: later)
    outputs = visible_outputs(ids)

    Enum.flat_map(ids, fn id ->
      messages =
        for %{section: "messages", prefix_visible: true} = block <- Map.get(inputs, id, []),
            do: block

      replies =
        for block <- Map.get(outputs, id, []),
            id == nearest or block.block_type != "reasoning",
            do: block

      messages ++ replies
    end)
  end

  defp visible_outputs(request_ids) do
    Repo.all(
      from rb in RequestBlock,
        join: c in ContentBlock,
        on: c.hash == rb.block_hash,
        where: rb.gateway_request_id in type(^request_ids, {:array, :binary_id}),
        where: rb.direction == "output" and rb.prefix_visible,
        order_by: [rb.gateway_request_id, rb.position],
        select: %{
          request_id: type(rb.gateway_request_id, Ecto.UUID),
          hash: rb.block_hash,
          prefix_visible: rb.prefix_visible,
          section: rb.section,
          message_index: rb.message_index,
          block_index: rb.block_index,
          role: c.role,
          block_type: c.block_type,
          char_len: c.char_len,
          token_len: c.token_len,
          cache_control: rb.cache_control,
          image_w: c.image_w,
          image_h: c.image_h
        }
    )
    |> Enum.group_by(& &1.request_id, &Map.delete(&1, :request_id))
  end

  # Everything the findings read of the request and its prefix parent, in
  # one query: attribution's budget and cache tiers, waste's prices, cache
  # truth's predecessor, and the shaped-row check (ADR-0145). Take the same
  # lock on the current request in this read. The parent remains an optional
  # projection and isn't locked, including on a break root with no parent.
  defp load_locked_findings(request_id) do
    row =
      Repo.one(
        from r in "gateway_requests",
          left_join: p in "gateway_requests",
          on: p.id == r.prefix_parent_id,
          where: r.id == ^Ecto.UUID.dump!(request_id),
          lock: fragment("FOR NO KEY UPDATE OF ?", r),
          select: %{
            id: type(r.id, Ecto.UUID),
            inline_derive_version: r.inline_derive_version,
            derived_at: type(r.derived_at, :utc_datetime_usec),
            session_id: type(r.derived_session_id, Ecto.UUID),
            derived_agent_id: type(r.derived_agent_id, Ecto.UUID),
            prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
            prefix_delta: r.prefix_delta,
            prefix_link: r.prefix_link,
            # A continuation's named chain: the turns between a parent found
            # up it and the child, or the history a bridged one re-read.
            prefix_break_detail: r.prefix_break_detail,
            attributed_at: type(r.attributed_at, :utc_datetime_usec),
            total_input_tokens: r.total_input_tokens,
            output_tokens: fragment("(?->>'output_tokens')::bigint", r.usage),
            reasoning_tokens: fragment("(?->>'reasoning_tokens')::bigint", r.usage),
            # The cache tiers, for the zone partition: a chained span whose
            # parent was fully cache-served splits into a write segment and a
            # fresh tail whose sizes these state exactly.
            input_tokens: fragment("(?->>'input_tokens')::bigint", r.usage),
            cache_read_tokens: fragment("(?->>'cache_read_tokens')::bigint", r.usage),
            cache_write_5m_tokens: fragment("(?->>'cache_write_5m_tokens')::bigint", r.usage),
            cache_write_1h_tokens: fragment("(?->>'cache_write_1h_tokens')::bigint", r.usage),
            # The repeat rule needs the class to know an unchainable
            # utility one-shot from an ordinary root, and the key plus the
            # timestamp to ask what this tenant had already sent.
            request_class: r.request_class,
            virtual_key_id: type(r.virtual_key_id, Ecto.UUID),
            requested_at: type(r.requested_at, :utc_datetime_usec),
            # Waste's prices and interruption, and the basis that says a
            # request was priced at $0.00 by policy (ADR-0300).
            usage: r.usage,
            cost_line_items: r.cost_line_items,
            unpriced: r.unpriced,
            cost_basis: r.cost_basis,
            cost_provenance: r.cost_provenance,
            interrupted: r.interrupted,
            # Cache truth's classification.
            egress_path: r.egress_path,
            prefix_break: r.prefix_break,
            shape_outcome: r.shape_outcome,
            parent_found: not is_nil(p.id),
            parent_visible_count: coalesce(p.prefix_visible_block_count, 0),
            # Whether the item this request referenced last is one its
            # parent returned: its reply, carried by reference.
            reply_by_reference:
              coalesce(
                fragment("? @> ARRAY[?]::text[]", p.served_item_ids, r.item_reference_id),
                false
              ),
            parent: %{
              usage: p.usage,
              completed_at: type(p.completed_at, :utc_datetime_usec),
              requested_at: type(p.requested_at, :utc_datetime_usec)
            }
          }
      )

    case row do
      nil -> nil
      %{parent_found: true} = row -> Map.delete(row, :parent_found)
      row -> row |> Map.delete(:parent_found) |> Map.put(:parent, nil)
    end
  end

  # Read back from the stored blocks rather than re-walking the body:
  # attribution must apportion over exactly the blocks that were recorded,
  # and those exist whether or not the payload was retained. Every column any
  # step reads — the prefix graph, attribution, cache truth and accretion
  # share the input read. The input is the sequence's reconstruction
  # (ADR-0146): a request stores only what its base does not supply.
  defp stored_blocks(request_id, "input"), do: DeriveInputReader.input_blocks(request_id)

  defp stored_blocks(request_id, "output") do
    Repo.all(
      from rb in RequestBlock,
        join: c in ContentBlock,
        on: c.hash == rb.block_hash,
        where: rb.gateway_request_id == ^request_id and rb.direction == "output",
        order_by: rb.position,
        select: %{
          hash: rb.block_hash,
          prefix_visible: rb.prefix_visible,
          section: rb.section,
          message_index: rb.message_index,
          block_index: rb.block_index,
          role: c.role,
          block_type: c.block_type,
          char_len: c.char_len,
          token_len: c.token_len,
          cache_control: rb.cache_control,
          image_w: c.image_w,
          image_h: c.image_h
        }
    )
  end

  # From the input blocks already in hand, not the capture (ADR-0146): the
  # capture is read only when the stored blocks cannot say what a message
  # was, which `Accretion.accrete_stored/2` decides.
  defp accrete(request_id, input) do
    case Accretion.load_for_accretion(request_id, body: :none) do
      nil -> :ok
      request -> Accretion.accrete_stored(request, input)
    end
  end

  defp write(request_id, edge, identity, derived_at) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.id == ^Ecto.UUID.dump!(request_id)),
      set: [
        prefix_parent_id: edge.parent_id && Ecto.UUID.dump!(edge.parent_id),
        prefix_delta: edge.delta,
        prefix_link: edge[:link] && Atom.to_string(edge.link),
        prefix_break: edge.break && Atom.to_string(edge.break),
        prefix_break_detail: encode_detail(edge.detail),
        derived_session_id: identity.session_id && Ecto.UUID.dump!(identity.session_id),
        session_method: Atom.to_string(identity.method),
        identity_conflict: identity.conflict,
        derived_at: derived_at,
        derive_version: @derive_version,
        inline_derive_version: -@derive_version
      ]
    )

    :ok
  end

  defp encode_detail(detail) when map_size(detail) == 0, do: nil
  defp encode_detail(detail), do: detail

  defp load(request_id) do
    Repo.one(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: %{
          id: type(r.id, Ecto.UUID),
          virtual_key_id: type(r.virtual_key_id, Ecto.UUID),
          agent_id: r.agent_id,
          resolved_model: r.resolved_model,
          # Schemaless queries return NaiveDateTime; the prefix scan does
          # DateTime arithmetic on this. Same trap Ixway.Observe.Chain
          # documents for row hashing.
          requested_at: type(r.requested_at, :utc_datetime_usec),
          completed_at: type(r.completed_at, :utc_datetime_usec),
          # Settlement-written, like the block columns: the stored response a
          # Responses continuation names.
          previous_response_id: r.previous_response_id,
          # ...and the stored output item it referenced last.
          item_reference_id: r.item_reference_id,
          total_input_tokens: r.total_input_tokens,
          # Whether a smaller continuation's fitting ancestor still leads
          # its prompt (`PrefixGraph`'s named-chain walk).
          cache_read_tokens: fragment("(?->>'cache_read_tokens')::bigint", r.usage),
          # A translated reply's id (`resp_ixway_…`): its backend stored
          # nothing, so it has no stored chain to walk or spread over.
          served_response_id: r.served_response_id,
          first_block_hash: r.first_block_hash,
          tools_fingerprint: r.tools_fingerprint,
          system_fingerprint: r.system_fingerprint,
          session_id: r.session_id,
          session_source: r.session_source,
          # Lifted onto the session it opens (`Identity.open/1`): the
          # client-asserted account and device, and the dialect the harness
          # is derived from.
          account_uuid: r.account_uuid,
          device_id: r.device_id,
          asserted_user: r.asserted_user,
          capture_provenance: r.capture_provenance,
          ingress_dialect: r.ingress_dialect,
          # Settlement-written, and needed by the prefix graph so a break on a
          # compaction can be diagnosed as one.
          request_class: r.request_class,
          # Settlement-written: whether a break root's reference is worth
          # deriving first (ADR-0282).
          in_thread: r.in_thread,
          routing_decision: r.routing_decision,
          inline_derive_version: r.inline_derive_version
        }
    )
  end

  defp timed(stage, work) do
    started = System.monotonic_time()

    try do
      work.()
    after
      elapsed = System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)
      Metrics.observe("ixway_derive_stage_seconds", [stage: stage], elapsed / 1_000_000)
    end
  end

  defp normalize(<<_::binary-16>> = raw), do: Ecto.UUID.load!(raw)
  defp normalize(id) when is_binary(id), do: id
end
