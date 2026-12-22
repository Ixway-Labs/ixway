defmodule Ixway.Observe.Tree do
  @moduledoc """
  Builds the accretion tree for one session.

  Stack: `session → agent → turn → message → block`, with an `overhead`
  residual per agent — and, since the tool-call layer, causal nesting inside
  it: a `tool_result` block hangs under the `tool_use` node that caused it,
  and a spawned subagent's whole subtree hangs under the Agent/Task call that
  spawned it (`Ixway.Observe.ToolCalls`). Depth is therefore per-node data,
  not a property of kind.

  ## The consumption pool is what makes the invariant true

  Every live attribution row for the session goes into a pool keyed by block
  hash, FIFO in attribution order. Each structural block node **takes exactly
  one row**. Whatever is left when the walk finishes becomes an explicit
  `overhead` node.

  That is not bookkeeping — it is the reason

      root.total == Σ live token_attributions

  holds *by construction* rather than by luck. A row cannot be silently
  dropped, because dropping is not a representable outcome: it is either
  claimed or it is in the residual. Anything that changes the tree's shape
  changes which node holds a token, never whether the session's total is
  right.

  It is also how compactions stay counted. A compaction is excluded from the
  thread but is still billed, so its attributions have no message to hang
  from — under a design where exclusion meant disappearance the root total
  would be short by exactly those tokens, silently. Here they land in the
  residual and are *counted*.

  ## `self` is the only width

  `total` is denormalized convenience, recomputed bottom-up on every rebuild.
  Only block and overhead nodes carry `self`; every structural node's width is
  the sum of what it contains, which is what makes the graph readable as
  containment rather than as a stacked bar.

  ## Rebuilds are whole-session, computed on read

  The reference implementation rebuilt on every request, which is O(n²) over a
  session and is exactly the failure to avoid. This module went through a
  throttled Oban rebuild (`TreeRebuild`, since deleted) before landing on
  compute-on-read: `Sessions.tree/1` computes when the cache cannot be
  trusted and `flame_nodes` is only a cache. Within a computation the
  whole session is walked, which is correct and simple; an incremental
  rebuild is a later optimization and `sort_key` is stable precisely so it
  can land without invalidating open UI state.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [to_integer: 1]

  alias Ixway.Observe.{Agent, FlameNode, Message, TokenAttribution, ToolCall}
  alias Ixway.Repo

  @doc """
  Computes the tree and stores it, replacing whatever was there.

  Returns the root total, which is the session's attributed token count.

  Production reads go through `Sessions.tree/1` (compute-on-read) and
  `record_total/1`; this compute+store+total convenience is kept for the
  golden tests, which lean on it heavily.
  """
  @spec build(session_id :: Ecto.UUID.t()) :: {:ok, non_neg_integer()}
  def build(session_id) do
    nodes = compute(session_id)

    # A skipped write is not a failed one: the lock is held by a transaction
    # writing the same content from the same rows, so the caller's guarantee —
    # that the stored tree matches the attributions — holds either way.
    _outcome = store(session_id, nodes)

    {:ok, root_total(nodes)}
  end

  @doc """
  Writes a computed tree into `flame_nodes`, as a cache.

  In one transaction, because the write is a delete followed by an insert and a
  reader arriving between them would see a session with no tree at all rather
  than an old one.

  Behind a **try**-lock, because this now runs on a read path: two people
  looking at the same live conversation both miss the cache at the same moment
  and both hold a correct answer already. One writes; the other returns
  `:skipped` immediately rather than queueing behind a two-thousand-row
  delete-and-insert it does not need. A blocking lock would serialise readers
  behind a cache write, which is the opposite of the point, and no lock at all
  leaves two transactions taking row locks on the same table with nothing
  guaranteeing they take them in the same order.

  The lock is a Postgres advisory lock keyed on the session, so it holds across
  the cluster and releases when the transaction ends — including when it ends
  badly.
  """
  # Postgres refuses a query with more than 65,535 bind parameters, and
  # `FlameNode` binds 13 per row, so an unchunked `insert_all` crashes once a
  # session's tree passes ~5,000 nodes — and `Sessions.tree/1` wraps this in a
  # rescue-free transaction, so that crash takes the page with it. 4,000 rows
  # binds 52,000, with room for a column or two more.
  @insert_chunk_rows 4_000

  @spec store(session_id :: Ecto.UUID.t(), nodes :: [map()]) :: :written | :skipped
  def store(session_id, nodes) do
    {:ok, outcome} =
      Repo.transaction(fn ->
        if lock_taken?(session_id) do
          Repo.delete_all(from n in FlameNode, where: n.session_id == ^session_id)

          nodes
          |> Enum.chunk_every(@insert_chunk_rows)
          |> Enum.each(&Repo.insert_all(FlameNode, &1))

          :written
        else
          :skipped
        end
      end)

    outcome
  end

  defp lock_taken?(session_id) do
    %{rows: [[taken?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [session_id])

    taken?
  end

  @doc """
  The session's attributed total, straight from the attribution rows.

  This is the conservation invariant read the other way round: the root total
  the provenance claim rests on *is* the sum of every live attribution, so the
  number can be had for one aggregate rather than a tree walk.

  This whole-session aggregate is the **reconciler**, not the steady state:
  per request the total moves by `shift_total/2` with the derive-computed
  delta (re-aggregating every attribution row in the session per
  derive made a session of n requests cost O(n²)). It runs at accretion
  reset and when a re-derivation moves a request between sessions.
  """
  @spec record_total(session_id :: Ecto.UUID.t()) :: non_neg_integer()
  def record_total(session_id) do
    total =
      Repo.one(
        from a in TokenAttribution,
          join: r in "gateway_requests",
          on: r.id == type(a.gateway_request_id, :binary_id),
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          where: is_nil(a.superseded_by),
          select: coalesce(sum(a.tokens), 0)
      )
      |> to_integer()

    Repo.update_all(
      from(s in Ixway.Observe.Session, where: s.id == ^session_id),
      set: [tree_total_tokens: total]
    )

    total
  end

  @doc """
  One request's live attributed tokens.

  The operand of `shift_total/2`: attribution reads it before replacing
  changed shares and sums the inserted rows in memory. Their difference is
  exactly how far the session's recorded total moves. Unchanged shares,
  including measured supersession pins, have zero delta. O(this request's rows) where
  `record_total/1` is O(the session's).
  """
  @spec request_total(request_id :: Ecto.UUID.t()) :: non_neg_integer()
  def request_total(request_id) do
    Repo.one(
      from a in TokenAttribution,
        where: a.gateway_request_id == ^request_id,
        where: is_nil(a.superseded_by),
        select: coalesce(sum(a.tokens), 0)
    )
    |> to_integer()
  end

  @doc """
  Moves the session's recorded total by a delta, atomically.

  Exactness is the caller's transaction to keep: `Derive` holds the request
  lock while attribution computes its delta and applies it inside
  the same transaction, so a crash rolls back rows and delta together and a
  retry can neither lose the delta nor apply it twice. The conservation
  invariant — the recorded total equals `record_total/1`'s aggregate — is
  what the equivalence tests pin.
  """
  @spec shift_total(session_id :: Ecto.UUID.t(), delta :: integer()) :: :ok
  def shift_total(_session_id, 0), do: :ok

  def shift_total(session_id, delta) do
    # coalesce, not a bare increment: sessions opened before this column was
    # seeded at insert hold NULL, and NULL + delta is NULL — the total would
    # silently stop existing instead of drifting detectably.
    Repo.update_all(
      from(s in Ixway.Observe.Session,
        where: s.id == ^session_id,
        update: [
          set: [tree_total_tokens: fragment("coalesce(?, 0) + ?", s.tree_total_tokens, ^delta)]
        ]
      ),
      []
    )

    :ok
  end

  @doc """
  The same tree, computed and handed back rather than stored.

  Split out of `build/1` so a caller can ask the question `build/1` answers
  without the write. The one that needs it is a *filtered* view: with
  `:request_ids`, only those requests' attributions enter the consumption pool,
  so the tree keeps its exact shape — the thread is the thread — and every
  frame's width becomes what those requests contributed to it. Frames that
  contributed nothing fall to zero and render as slivers, which is already how
  an unattributed block is drawn.

  **The conservation invariant is narrower here.** `build/1`'s root total is
  every live attribution in the session, which is the provenance claim. A
  filtered root total is every live attribution *of the matching requests*. It
  is the same arithmetic over a smaller pool and it is still exact, but it is
  not the session's attributed total and must never be labelled as one.
  """
  @spec compute(session_id :: Ecto.UUID.t(), opts :: keyword()) :: [map()]
  def compute(session_id, opts \\ []), do: explain(session_id, opts).nodes

  @doc """
  Computes the tree and a metadata-only breakdown of its unplaced attribution.

  The breakdown is collected from the actual consumption pool, before each
  drain. Its mutually exclusive categories describe section and placement,
  never inferred causes. The breakdown contains no content, hashes or row
  identities.
  Unlike the numeric flame-node cache, this result retains the explanation;
  readers should reuse it while the session and request filter are unchanged.
  """
  @spec explain(session_id :: Ecto.UUID.t(), opts :: keyword()) :: map()
  def explain(session_id, opts \\ []) do
    agents = load_agents(session_id)
    {spawn_index, result_index} = load_tool_calls(session_id)

    root_id = Ecto.UUID.generate()

    state = %{
      session_id: session_id,
      pool: load_pool(session_id, opts),
      matches: MapSet.new(),
      unplaced: %{},
      # {agent_id, use_block_hash} → the built tool_use node's slot, so a
      # result block and a spawned subtree can hang under the call that
      # caused them.
      uses: %{},
      spawn_index: spawn_index,
      result_index: result_index,
      agents: Map.new(agents, &{&1.id, &1}),
      turns: load_turns(session_id),
      built: MapSet.new(),
      now: DateTime.utc_now()
    }

    # A spawned agent is built where its spawning tool_use block is walked;
    # only unspawned agents (and any whose spawning block never made it into
    # a thread — see below) sit directly under the root.
    spawned_ids = spawn_index |> Map.values() |> MapSet.new()
    roots = Enum.reject(agents, &MapSet.member?(spawned_ids, &1.id))

    {agent_nodes, state} =
      roots
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {agent, index}, state ->
        build_agent(agent, root_id, "0000." <> pad(index + 1), 1, state)
      end)

    # A spawn edge whose use block was never walked — the call's message
    # filtered out, or a link written against a thread since reset — leaves
    # the child with nowhere to nest. Root level rather than dropped: the
    # agent's rows are in the pool and the conservation claim does not care
    # where the subtree hangs.
    {leftover_nodes, state} =
      agents
      |> Enum.reject(&MapSet.member?(state.built, &1.id))
      |> Enum.with_index(length(roots) + 1)
      |> Enum.map_reduce(state, fn {agent, index}, state ->
        build_agent(agent, root_id, "0000." <> pad(index), 1, state)
      end)

    nodes = List.flatten(agent_nodes ++ leftover_nodes)
    now = state.now

    root = %{
      id: root_id,
      session_id: session_id,
      parent_id: nil,
      sort_key: "0000",
      depth: 0,
      kind: "session",
      name: "session",
      self_tokens: 0,
      total_tokens: 0,
      method: nil,
      ref_kind: "session",
      ref_id: session_id,
      inserted_at: now
    }

    # Rows left after draining the session's agents still contribute to its
    # total, even when no thread claimed them.
    orphan_rows = state.pool |> Map.values() |> Enum.flat_map(&pool_rows/1)
    orphans = Enum.sum(Enum.map(orphan_rows, & &1.tokens))
    state = explain_rows(state, orphan_rows)

    orphan_node =
      if orphans > 0 do
        # Attributions belonging to no agent at all — utility one-shots and
        # probes, which are billed but never accreted into a thread. Session
        # level, and still inside the root total.
        [residual(root_id, session_id, "0000.9999", 1, "outside any thread", orphans, now)]
      else
        []
      end

    nodes = totalled([root | nodes] ++ orphan_node)
    unplaced = state.unplaced |> Map.values() |> Enum.sort_by(& &1.category)
    unplaced_tokens = Enum.sum(Enum.map(unplaced, & &1.total_tokens))
    total = root_total(nodes)

    %{
      nodes: nodes,
      unplaced: unplaced,
      total_tokens: total,
      unplaced_tokens: unplaced_tokens,
      placed_tokens: total - unplaced_tokens
    }
  end

  @doc """
  Removes unplaced frames from a conversation display and recomputes totals.

  The returned root counts placed attribution only. Accounting trees, the
  billed view and composition must keep using their original nodes.
  """
  @spec conversation(nodes :: [map()]) :: [map()]
  def conversation(nodes) do
    nodes |> Enum.reject(&(&1.kind == "overhead")) |> totalled()
  end

  defp build_agent(agent, parent_node_id, sort_key, depth, state) do
    state = %{state | built: MapSet.put(state.built, agent.id)}
    agent_node_id = Ecto.UUID.generate()

    turns = Map.get(state.turns, agent.id, [])

    {turn_nodes, state} =
      turns
      |> turn_indexes()
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {{turn, number}, turn_index}, state ->
        build_turn(
          turn,
          number,
          agent_node_id,
          sort_key <> "." <> pad(turn_index + 1),
          depth + 1,
          agent.id,
          state
        )
      end)

    # Rows belonging to this agent that no message claimed — a compaction's
    # tokens, an interrupted stream's, anything excluded from the thread.
    {agent_pool, pool} = Map.pop(state.pool, agent.id, %{})
    rows = pool_rows(agent_pool)
    residual_tokens = Enum.sum(Enum.map(rows, & &1.tokens))
    state = explain_rows(%{state | pool: pool}, rows)

    residual_node =
      if residual_tokens > 0 do
        [
          residual(
            agent_node_id,
            state.session_id,
            sort_key <> ".9999",
            depth + 1,
            "not in thread",
            residual_tokens,
            state.now
          )
        ]
      else
        []
      end

    node = %{
      id: agent_node_id,
      session_id: state.session_id,
      parent_id: parent_node_id,
      sort_key: sort_key,
      depth: depth,
      kind: "agent",
      name: agent.kind,
      self_tokens: 0,
      total_tokens: 0,
      method: nil,
      ref_kind: "agent",
      ref_id: agent.id,
      inserted_at: state.now
    }

    {[node | List.flatten(turn_nodes)] ++ residual_node, state}
  end

  # Messages before the thread's first boundary — a chat-completions system
  # prompt sent as message 0 — belong to no turn (`turn_id` nil, see
  # `Accretion`). They keep a frame at turn depth so the stack stays aligned,
  # but are not numbered or linked as a turn: drawn as "turn 1" they read as
  # an unlabeled first turn in every such session, and pushed every real turn
  # one number out of step with the labels and Replay.
  defp turn_frame(%{id: nil, messages: messages}, _index) do
    name =
      if Enum.all?(messages, &(&1.role in ["system", "developer"])),
        do: "system prompt",
        else: "before the first turn"

    {name, nil}
  end

  defp turn_frame(_turn, index), do: {"turn #{index + 1}", "turn"}

  # Real turns are numbered from 1 however many turnless groups precede them.
  defp turn_indexes(turns) do
    turns
    |> Enum.map_reduce(0, fn
      %{id: nil} = turn, number -> {{turn, number}, number}
      turn, number -> {{turn, number}, number + 1}
    end)
    |> elem(0)
  end

  defp build_turn(turn, index, agent_node_id, sort_key, depth, owner, state) do
    turn_id = Ecto.UUID.generate()
    {name, ref_kind} = turn_frame(turn, index)

    {message_nodes, state} =
      turn.messages
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {message, message_index}, state ->
        build_message(
          message,
          turn_id,
          sort_key <> "." <> pad(message_index + 1),
          depth + 1,
          owner,
          state
        )
      end)

    node = %{
      id: turn_id,
      session_id: state.session_id,
      parent_id: agent_node_id,
      sort_key: sort_key,
      depth: depth,
      kind: "turn",
      name: name,
      self_tokens: 0,
      total_tokens: 0,
      method: nil,
      ref_kind: ref_kind,
      ref_id: turn.id,
      inserted_at: state.now
    }

    {[node | List.flatten(message_nodes)], state}
  end

  defp build_message(message, turn_node_id, sort_key, depth, owner, state) do
    message_id = Ecto.UUID.generate()
    message_slot = %{id: message_id, sort_key: sort_key, depth: depth}

    {block_nodes, state} =
      message.blocks
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {block, block_index}, state ->
        build_block(block, block_index, message_slot, owner, state)
      end)

    node = %{
      id: message_id,
      session_id: state.session_id,
      parent_id: turn_node_id,
      sort_key: sort_key,
      depth: depth,
      kind: "message",
      name: message.role,
      self_tokens: 0,
      total_tokens: 0,
      method: nil,
      ref_kind: "message",
      ref_id: message.id,
      inserted_at: state.now
    }

    {[node | List.flatten(block_nodes)], state}
  end

  # The only place tokens enter the tree: one structural node claims one
  # attribution row.
  #
  # Where the node hangs is the tool-call layer's contribution. A block is a
  # child of its message — unless it is a tool_result whose call is already in
  # this agent's walk, in which case it nests under the tool_use node that
  # caused it; and a tool_use that spawned a subagent gets that agent's whole
  # subtree built beneath it. Causal containment, same conservation: the pool
  # does not care where a claim was made from.
  defp build_block(block, index, message_slot, owner, state) do
    {claim, pool} = take(state.pool, block.block_hash, owner)

    matches =
      state.matches
      |> MapSet.put({block.block_hash, owner})
      |> MapSet.put({block.block_hash, nil})

    state = %{state | pool: pool, matches: matches}

    {parent, state} = block_slot(block, index, message_slot, owner, state)

    node = %{
      id: Ecto.UUID.generate(),
      session_id: state.session_id,
      parent_id: parent.id,
      sort_key: parent.sort_key,
      depth: parent.depth,
      kind: "block",
      name: block_name(block),
      self_tokens: claim.tokens,
      total_tokens: 0,
      method: claim.method,
      ref_kind: "block",
      ref_id: Base.encode16(block.block_hash, case: :lower),
      inserted_at: state.now
    }

    state = register_use(node, block, owner, state)
    {spawn_nodes, state} = build_spawned(node, block, owner, state)

    {[node | spawn_nodes], state}
  end

  # A tool_result nests under its call when the use node exists; anything
  # else — including a result whose call sits in a part of the thread this
  # walk never visited — stays under its message.
  defp block_slot(block, index, message_slot, owner, state) do
    with "tool_result" <- block.block_type,
         %{} = call <- state.result_index[{owner, block.block_hash}],
         %{} = use_slot <- state.uses[{owner, call.use_block_hash}] do
      child_slot(use_slot, {owner, call.use_block_hash}, state)
    else
      _not_nested ->
        {%{
           id: message_slot.id,
           sort_key: message_slot.sort_key <> "." <> pad(index + 1),
           depth: message_slot.depth + 1
         }, state}
    end
  end

  # Allocates the next child position under a tool_use node.
  defp child_slot(use_slot, use_key, state) do
    kids = use_slot.kids + 1
    state = put_in(state.uses[use_key].kids, kids)

    {%{
       id: use_slot.id,
       sort_key: use_slot.sort_key <> "." <> pad(kids),
       depth: use_slot.depth + 1
     }, state}
  end

  # A tool_use block's node is the anchor its result and its spawned agent
  # nest under. The hash embeds the wire id, so it is unique per call —
  # `put_new` is only belt for a client that re-sends the same call block on
  # two branches, where the first walk keeps the anchor.
  defp register_use(node, %{block_type: "tool_use", block_hash: hash}, owner, state) do
    slot = %{id: node.id, sort_key: node.sort_key, depth: node.depth, kids: 0}
    %{state | uses: Map.put_new(state.uses, {owner, hash}, slot)}
  end

  defp register_use(_node, _block, _owner, state), do: state

  defp build_spawned(node, %{block_type: "tool_use", block_hash: hash}, owner, state) do
    with agent_id when is_binary(agent_id) <- state.spawn_index[{owner, hash}],
         false <- MapSet.member?(state.built, agent_id),
         %{} = agent <- state.agents[agent_id] do
      {slot, state} = child_slot(state.uses[{owner, hash}], {owner, hash}, state)
      build_agent(agent, node.id, slot.sort_key, slot.depth, state)
    else
      _not_spawned -> {[], state}
    end
  end

  defp build_spawned(_node, _block, _owner, state), do: {[], state}

  defp block_name(%{block_type: type, tool_name: nil}), do: type
  defp block_name(%{block_type: type, tool_name: name}), do: "#{type} #{name}"

  # Claims one attribution row for this block on behalf of `owner`.
  #
  # Owners share block hashes, so each gets a separate queue for a hash. The
  # unowned queue is available to any agent. Compare the heads in original
  # ledger order, so an earlier unowned row precedes a later owned row.
  defp take(pool, hash, owner) do
    owned = get_in(pool, [owner, hash])
    unowned = get_in(pool, [nil, hash])
    {bucket, rows} = earlier(owned, unowned, owner)

    case rows do
      [{%{tokens: tokens, method: method}, _position} | rest] ->
        hashes = Map.fetch!(pool, bucket)
        hashes = if rest == [], do: Map.delete(hashes, hash), else: Map.put(hashes, hash, rest)
        {%{tokens: tokens, method: method}, Map.put(pool, bucket, hashes)}

      nil ->
        {%{tokens: 0, method: nil}, pool}
    end
  end

  defp earlier(owned, nil, owner), do: {owner, owned}

  defp earlier([{_, own} | _] = owned, [{_, free} | _], owner) when own < free,
    do: {owner, owned}

  defp earlier(_owned, unowned, _owner), do: {nil, unowned}

  defp pool_rows(hashes) do
    for {_hash, rows} <- hashes, {row, _position} <- rows, do: row
  end

  defp explain_rows(state, rows) do
    groups =
      Enum.reduce(rows, state.unplaced, fn row, groups ->
        category = unplaced_category(row, state.matches)

        initial = %{
          category: category,
          input_tokens: 0,
          output_tokens: 0,
          total_tokens: 0,
          classes: %{},
          interrupted_tokens: 0
        }

        direction = if row.direction == "input", do: :input_tokens, else: :output_tokens

        Map.update(groups, category, add_share(initial, direction, row), fn group ->
          add_share(group, direction, row)
        end)
      end)

    %{state | unplaced: groups}
  end

  defp add_share(group, direction, row) do
    group
    |> Map.update!(direction, &(&1 + row.tokens))
    |> Map.update!(:total_tokens, &(&1 + row.tokens))
    |> Map.update!(
      :classes,
      &Map.update(&1, row.request_class || "unknown", row.tokens, fn n -> n + row.tokens end)
    )
    |> Map.update!(:interrupted_tokens, &(&1 + if(row.interrupted, do: row.tokens, else: 0)))
  end

  defp unplaced_category(%{section: "system"}, _matches), do: "system"
  defp unplaced_category(%{section: "tools"}, _matches), do: "tools"

  defp unplaced_category(%{section: "messages"} = row, matches) do
    if MapSet.member?(matches, {row.block_hash, row.agent_id}),
      do: "additional",
      else: "unmatched"
  end

  defp unplaced_category(_row, _matches), do: "other"

  defp residual(parent_id, session_id, sort_key, depth, name, tokens, now) do
    %{
      id: Ecto.UUID.generate(),
      session_id: session_id,
      parent_id: parent_id,
      sort_key: sort_key,
      depth: depth,
      kind: "overhead",
      name: name,
      self_tokens: tokens,
      total_tokens: 0,
      # `residual`, not nil and not `usage_exact`. It is arithmetic on two
      # exact numbers, so calling it an estimate would be wrong — but it is
      # also where every shortfall upstream of it lands, so rendering it with
      # the confidence of a measurement is worse. It carries the largest number
      # in the tree; "every number carries a provenance method" is not
      # satisfied by leaving that one blank.
      method: "unplaced",
      ref_kind: nil,
      ref_id: nil,
      inserted_at: now
    }
  end

  # Bottom-up: a node's total is its own self plus everything it contains.
  defp totalled(nodes) do
    by_parent = Enum.group_by(nodes, & &1.parent_id)
    totals = accumulate(nodes, by_parent)

    Enum.map(nodes, fn node -> %{node | total_tokens: Map.fetch!(totals, node.id)} end)
  end

  defp accumulate(nodes, by_parent) do
    nodes
    |> Enum.sort_by(& &1.depth, :desc)
    |> Enum.reduce(%{}, fn node, totals ->
      children = Map.get(by_parent, node.id, [])
      child_total = children |> Enum.map(&Map.get(totals, &1.id, 0)) |> Enum.sum()
      Map.put(totals, node.id, node.self_tokens + child_total)
    end)
  end

  defp root_total(nodes) do
    Enum.find_value(nodes, 0, fn node -> node.kind == "session" && node.total_tokens end)
  end

  defp load_pool(session_id, opts) do
    Repo.all(
      from a in TokenAttribution,
        join: r in "gateway_requests",
        on: r.id == type(a.gateway_request_id, :binary_id),
        left_join: c in Ixway.Observe.ContentBlock,
        on: c.hash == a.block_hash,
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        where: is_nil(a.superseded_by),
        where: ^request_filter(Keyword.get(opts, :request_ids)),
        order_by: [asc: r.requested_at, asc: a.inserted_at],
        select: %{
          block_hash: a.block_hash,
          tokens: a.tokens,
          method: a.method,
          agent_id: a.agent_id,
          direction: a.direction,
          section: c.section,
          request_class: r.request_class,
          interrupted: r.interrupted
        }
    )
    |> Enum.with_index()
    |> Enum.group_by(fn {row, _} -> row.agent_id end)
    |> Map.new(fn {owner, rows} ->
      {owner, Enum.group_by(rows, fn {row, _} -> row.block_hash end)}
    end)
  end

  # `true` rather than a branch on the query: an absent filter has to compile to
  # the same query the unfiltered path always ran, not to a second one that
  # might drift from it.
  defp request_filter(nil), do: true

  defp request_filter(ids) do
    dynamic([a, _r], type(a.gateway_request_id, Ecto.UUID) in ^ids)
  end

  # Two lookups off one read: which use block spawned which agent, and which
  # result block answers which use. Both keyed with the owning agent, and the
  # hashes embed the wire's tool_use_id, so each key names exactly one call.
  defp load_tool_calls(session_id) do
    rows =
      Repo.all(
        from t in ToolCall,
          where: t.session_id == ^session_id,
          select: %{
            agent_id: t.agent_id,
            use_block_hash: t.use_block_hash,
            result_block_hash: t.result_block_hash,
            spawned_agent_id: t.spawned_agent_id
          }
      )

    spawn_index =
      for %{agent_id: owner, use_block_hash: hash, spawned_agent_id: child} <- rows,
          not is_nil(child) and not is_nil(hash),
          into: %{},
          do: {{owner, hash}, child}

    result_index =
      for %{agent_id: owner, use_block_hash: use, result_block_hash: result} <- rows,
          not is_nil(result) and not is_nil(use),
          into: %{},
          do: {{owner, result}, %{use_block_hash: use}}

    {spawn_index, result_index}
  end

  defp load_agents(session_id) do
    Repo.all(
      from a in Agent,
        where: a.session_id == ^session_id,
        order_by: [asc: a.first_seen_at],
        select: %{id: a.id, kind: a.kind}
    )
  end

  # Read the session in two queries so each spawned agent can reuse the same
  # message and block snapshot, including agents visited from inside a turn.
  defp load_turns(session_id) do
    messages =
      Repo.all(
        from m in Message,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: a.session_id == ^session_id,
          order_by: [asc: m.agent_id, asc: m.seq, asc: m.inserted_at],
          select: {m.agent_id, %{id: m.id, seq: m.seq, role: m.role, turn_id: m.turn_id}}
      )

    blocks = if messages == [], do: %{}, else: load_message_blocks(session_id)

    messages
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {agent_id, messages} -> {agent_id, group_turns(messages, blocks)} end)
  end

  defp group_turns(messages, blocks) do
    messages
    |> Enum.map(&Map.put(&1, :blocks, Map.get(blocks, &1.id, [])))
    |> Enum.group_by(& &1.turn_id)
    |> Enum.map(fn {turn_id, turn_messages} -> %{id: turn_id, messages: turn_messages} end)
    # By the first message's `seq`, not its `id`. `Enum.group_by/2` returns a
    # map, so the turns arrive in hash order and had to be sorted — but `id` is
    # a v4 UUID minted at accretion, so sorting by it ordered the conversation
    # randomly. Turn 1 rendered fourth on the reference corpus, and `sort_key`
    # is assigned from this index, so the whole flame graph inherited it.
    |> Enum.sort_by(fn %{messages: [first | _]} -> first.seq end)
  end

  defp load_message_blocks(session_id) do
    Repo.all(
      from mb in Ixway.Observe.MessageBlock,
        join: m in Message,
        on: m.id == mb.message_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        join: c in Ixway.Observe.ContentBlock,
        on: c.hash == mb.block_hash,
        where: a.session_id == ^session_id,
        order_by: mb.position,
        select: %{
          message_id: mb.message_id,
          block_hash: mb.block_hash,
          block_type: c.block_type,
          tool_name: c.tool_name
        }
    )
    |> Enum.group_by(& &1.message_id)
  end

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(4, "0")
end
