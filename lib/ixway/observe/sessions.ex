defmodule Ixway.Observe.Sessions do
  @moduledoc """
  Read queries over reconstructed conversations and their trees.

  The tree is computed on read (`tree/1`), with `flame_nodes` as a cache;
  zooming and breadcrumbs (`descendants/3`, `trail/2`) are filters over nodes
  already in hand — `sort_key` is a materialized path, so both are prefix
  matches, no recursion and no extra round trips.
  """

  import Ecto.Query
  import Ixway.Observe.Coerce, only: [to_integer: 1]
  import Ixway.Observe.UsageSQL, only: [total_input: 1]

  alias Ixway.Accounts.User
  alias Ixway.Intel
  alias Ixway.Intel.{ClusterAssignment, FingerprintedTurn, PromptCluster}

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    FlameNode,
    Message,
    MessageBlock,
    RequestBlock,
    RequestRecord,
    Session,
    TokenAttribution,
    ToolCall,
    Tree
  }

  alias Ixway.Observe.Extract.{
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    WorkContext,
    WorkProduct
  }

  alias Ixway.Operator.Settings
  alias Ixway.Org
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @doc "One session by id, or `nil`."
  @spec get(id :: String.t()) :: Session.t() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Session, uuid)
      :error -> nil
    end
  end

  # A tree older than this is rewritten on the next miss. Cheap enough to do
  # per page load, wasteful to do per keystroke on a live session — and the
  # reader never waits on it either way, because a miss returns the freshly
  # computed nodes and stores them afterwards.
  @cache_min_interval_ms 10_000

  @doc """
  Every node of a session's tree, and whether it came from the cache.

  ## The tree is computed, and `flame_nodes` is a cache of it

  It used to be the other way round: a throttled Oban job rebuilt the table
  every 15 seconds and the page read whatever was there, so a live conversation
  was up to half a minute behind itself and the page carried a banner
  apologising for it. That throttle also had a starvation bug in it once,
  which is the failure mode a periodic rebuild invites.

  Measured, the premise was wrong. Computing a session's tree from its
  attribution rows costs **23ms** on the largest session on record — 314
  requests, 7,615 attributions, 1,864 nodes — against 7ms to read the stored
  one. Three times a read, for a number that is never stale. So the tree is
  computed when the cache cannot be trusted, and the stored copy exists only to
  keep that cost off very large sessions and repeat loads.

  Freshness is the same comparison the staleness banner used to make: a cache
  written before the session's most recent derivation is a cache that has not
  seen it.
  """
  @spec tree(session_id :: Ecto.UUID.t()) :: {[FlameNode.t()], :cached | :computed}
  def tree(session_id) do
    case cached_tree(session_id) do
      {:ok, nodes} ->
        {nodes, :cached}

      :stale ->
        nodes = Tree.compute(session_id)
        maybe_store(session_id, nodes)
        {Enum.map(nodes, &struct(FlameNode, &1)), :computed}
    end
  end

  defp cached_tree(session_id) do
    built =
      Repo.one(
        from n in FlameNode, where: n.session_id == ^session_id, select: max(n.inserted_at)
      )

    derived = last_derived_at(session_id)

    if fresh?(built, derived) do
      {:ok,
       Repo.all(from n in FlameNode, where: n.session_id == ^session_id, order_by: n.sort_key)}
    else
      :stale
    end
  end

  # No derivation at all means nothing to be behind; no cache means no cache.
  defp fresh?(nil, _derived), do: false
  defp fresh?(_built, nil), do: true
  defp fresh?(built, derived), do: NaiveDateTime.compare(built, derived) != :lt

  defp last_derived_at(session_id) do
    Repo.one(
      from r in "gateway_requests",
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        select: max(r.derived_at)
    )
  end

  # The reader already has its answer; this only decides whether to leave it
  # behind for the next one. Rate-limited so a viewer watching a busy
  # conversation does not rewrite a two-thousand-row table every render.
  defp maybe_store(session_id, nodes) do
    written =
      Repo.one(
        from n in FlameNode, where: n.session_id == ^session_id, select: max(n.inserted_at)
      )

    if stale_enough?(written) do
      Tree.store(session_id, nodes)
    end

    :ok
  end

  defp stale_enough?(nil), do: true

  defp stale_enough?(written) do
    NaiveDateTime.diff(NaiveDateTime.utc_now(), written, :millisecond) >= @cache_min_interval_ms
  end

  @doc """
  The tree rooted at `sort_key`, bounded in depth.

  `sort_key` is a materialized path, so "everything under this node" is a
  prefix match. That used to be an indexed range scan; it is a filter over
  nodes already in hand now that `tree/1` may have computed them, which for a
  two-thousand-node tree is not a cost worth a round trip to avoid.

  Production callers hold the tree already and use `descendants/3` directly;
  this load-then-filter convenience is kept for the LiveView tests.
  """
  @spec subtree(session_id :: Ecto.UUID.t(), sort_key :: String.t(), opts :: keyword()) ::
          [FlameNode.t()]
  def subtree(session_id, sort_key, opts \\ []) do
    {nodes, _source} = tree(session_id)
    descendants(nodes, sort_key, opts)
  end

  @doc "The nodes at or under `sort_key`, from a tree already loaded."
  @spec descendants(nodes :: [FlameNode.t()], sort_key :: String.t(), opts :: keyword()) ::
          [FlameNode.t()]
  def descendants(nodes, sort_key, opts \\ []) do
    max_depth = depth_of(sort_key) + Keyword.get(opts, :depth, 6)
    prefix = sort_key <> "."

    nodes
    |> Enum.filter(fn node ->
      node.depth <= max_depth and
        (node.sort_key == sort_key or String.starts_with?(node.sort_key, prefix))
    end)
    |> Enum.sort_by(& &1.sort_key)
  end

  @doc """
  The path down to `sort_key` inclusive, from a tree already loaded.

  This is the flame graph's breadcrumb trail. `sort_key` is a materialized
  path, so every ancestor's key is one of its own prefixes — the trail is a
  filter over nodes in hand, with no recursion and no round trip per level.

  Returns `[]` when the key names no node, which is what a stale zoom looks
  like after a rebuild reshapes the tree.
  """
  @spec trail(nodes :: [FlameNode.t()], sort_key :: String.t()) :: [FlameNode.t()]
  def trail(nodes, sort_key) do
    keys = ancestor_keys(sort_key)

    nodes |> Enum.filter(&(&1.sort_key in keys)) |> Enum.sort_by(& &1.sort_key)
  end

  defp ancestor_keys(sort_key) do
    sort_key
    |> String.split(".")
    |> Enum.scan(fn segment, prefix -> prefix <> "." <> segment end)
  end

  @doc """
  What the session was billed, what is attributed, and the gap between them.

  The gap is **replay cost** — what was paid to re-send context already sent —
  and naming it is what makes `billed = attributable + replay` true by
  definition rather than a shortfall someone tries to "fix" by re-charging
  replayed history.

  The identity is per-direction. `billed` is `total_input_tokens`, so only
  *input* attributions may be subtracted from it; folding output rows in
  understates replay cost by the whole output volume. That went unnoticed
  while the reference corpus had no output attributions at all, and started
  being wrong the day output-side attribution shipped.
  """
  @spec reconciliation(session_id :: Ecto.UUID.t()) :: map()
  def reconciliation(session_id) do
    billed =
      Repo.one(
        from r in "gateway_requests",
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          select: sum(r.total_input_tokens)
      )
      |> to_integer()

    attributed = attributed(session_id, "input")
    output = attributed(session_id, "output")

    replay = max(billed - attributed, 0)

    %{
      billed: billed,
      attributed: attributed,
      output: output,
      replay: replay,
      replay_pct: percentage(replay, billed)
    }
  end

  defp attributed(session_id, direction) do
    Repo.one(
      from a in TokenAttribution,
        join: r in "gateway_requests",
        on: type(r.id, Ecto.UUID) == a.gateway_request_id,
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        where: is_nil(a.superseded_by),
        where: a.direction == ^direction,
        select: sum(a.tokens)
    )
    |> to_integer()
  end

  # The overview's default recency window. The aggregate underneath is a
  # GROUP BY over the ledger, and the ledger has no retention (it accrues
  # forever) — unbounded, this query's cost grows with all traffic ever, and
  # `/sessions` re-runs it every couple of seconds per viewer.
  @overview_days 7

  # The class of a client's housekeeping beside a conversation — a title, a
  # model check (`IxwayWeb.Terms`). See `housekeeping_clause/4`.
  @housekeeping_class "utility"

  @doc """
  One row per conversation, newest activity first.

  Replaces the two tables `/sessions` used to carry, which keyed on different
  things and could not be read together: the top one grouped the ledger by the
  session id the **client asserted**, the bottom listed reconstructed `Session`
  rows by **UUID**. A conversation could be in either without being in the
  other — a client that sends no header has no asserted key at all, and a
  request settled thirty seconds ago has no reconstruction yet — so a reader
  comparing them was comparing two different populations and nothing said so.

  Grouping is by `derived_session_id` where derivation has run, and by the
  asserted key where it has not. A row therefore carries `derived?`: only a
  derived row has a tree and a timeline to open. The pending ones are transient
  by construction — derivation is an Oban job that runs seconds after
  settlement — but dropping them means a live conversation is invisible on the
  page whose job is to list conversations.

  ## Options

    * `:limit` — rows returned, default 200, capped at 500.
    * `:offset` — rows skipped in the combined newest-first ordering, default 0.
    * `:filter` — an `Ixway.Query.Filter` over the `sessions` entity, the
      spec `/sessions` speaks (and `/turns` and `/workforce` will). Request
      fields (`key`, `model`, `backend`, `request_class`, `user`) narrow the
      *requests* grouped, so a session appears when at least one of its
      requests survives — a conversation that happens to contain one excluded
      request is still a conversation; label fields (`archetype`, `outcome`,
      `purpose`) narrow by the session's own insight. Its time range replaces
      `:since`.
    * `:since` — a `DateTime`; only requests at or after it count. Defaults to
      #{@overview_days} days ago when the filter carries no range. Without a
      bound this aggregate is O(every request ever recorded) and is re-run
      every couple of seconds per viewer of `/sessions` — the page is
      "recently active conversations", and a session idle past the window
      dropping off it is the intended meaning, not a loss.

    * `:users` — `true` to attach `users`: the accounts that own a
      *personal* key one of the session's (filtered) requests authenticated
      with, as `%{id, email}` sorted by email, read in one query over the rows
      returned. Default `false`, which attaches `nil`: naming people is the
      caller's disclosure decision (`Ixway.Org.Gate`), not this query's.

    * `:people` — `true` to attach attributed `people` as `%{id, display_name}`,
      resolved from the filtered requests' current identity claims just as in
      Workforce, independent of key custody. Default `false` attaches `nil`;
      the caller must apply `Ixway.Org.Gate` before requesting names or
      disclosing prose beside them.

  The labeler's own sessions (`ixway_extraction`) are *not* excluded here:
  that is the page's default chip, visible and removable, not a hidden rule
  of the query. Housekeeping-only sessions are the same: each row
  carries `housekeeping_only` (`housekeeping_clause/4` says what counts), and
  `/sessions` hides those by a second default chip, not here.

  ## Users are key custody, never assertion

  A session's user is whoever *owns the key* that authenticated it — a fact
  the gateway established — never the user id the client put in metadata
  (`account_uuid`), which is attribution and confers nothing. Service and
  legacy keys have no owning person, and neither does a request no key
  admitted, so such a session has no user: `[]`, not a guess. A session
  driven through several people's personal keys lists each of them.
  """
  @spec overview(opts :: keyword()) :: [map()]
  def overview(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 200) |> min(500)
    offset = max(Keyword.get(opts, :offset, 0), 0)
    filter = Keyword.get(opts, :filter)
    since = if windowed?(filter), do: nil, else: Keyword.get_lazy(opts, :since, &default_since/0)

    combined = overview_rows(since, filter)

    from(row in subquery(combined),
      order_by: [desc: row.last_at, asc: row.asserted_key, asc_nulls_first: row.id],
      limit: ^limit,
      offset: ^offset
    )
    |> Repo.all()
    |> Enum.map(&integers/1)
    |> attach_purposes()
    |> attach_users(Keyword.get(opts, :users, false))
    |> attach_people(Keyword.get(opts, :people, false), since, filter)
  end

  @doc "Count every conversation in the session index's filtered population, before pagination."
  @spec overview_count(filter :: Filter.t()) :: non_neg_integer()
  def overview_count(%Filter{} = filter) do
    since = if windowed?(filter), do: nil, else: default_since()
    Repo.aggregate(subquery(overview_rows(since, filter)), :count)
  end

  defp overview_rows(since, filter) do
    pending = pending_rows(since, filter)
    derived_rows(since, filter) |> union_all(^pending)
  end

  # The owners of the personal keys behind each row, resolved to emails in
  # one query over every id the page is about to render, never per row.
  defp attach_users(rows, false),
    do: Enum.map(rows, &(&1 |> Map.delete(:owner_ids) |> Map.put(:users, nil)))

  defp attach_users(rows, true) do
    ids = rows |> Enum.flat_map(& &1.owner_ids) |> Enum.uniq()

    emails =
      if ids == [],
        do: %{},
        else: Map.new(Repo.all(from u in User, where: u.id in ^ids, select: {u.id, u.email}))

    Enum.map(rows, fn row ->
      users =
        for id <- row.owner_ids, email = emails[id], do: %{id: id, email: email}

      row |> Map.delete(:owner_ids) |> Map.put(:users, Enum.sort_by(users, & &1.email))
    end)
  end

  defp attach_people(rows, false, _since, _filter),
    do: Enum.map(rows, &Map.put(&1, :people, nil))

  defp attach_people([], true, _since, _filter), do: []

  defp attach_people(rows, true, since, filter) do
    derived = for %{derived?: true, id: id} <- rows, do: id
    pending = for %{derived?: false, asserted_key: key} <- rows, do: key
    mapping = Org.global_mapping()

    # Resolve distinct claims in one bounded read, using the same request
    # window and filters as the overview (including session-label clauses).
    people =
      from(r in RequestRecord,
        as: :request,
        left_join: s in Session,
        as: :session,
        on: s.id == r.derived_session_id,
        left_join: k in assoc(r, :virtual_key),
        as: :key,
        left_join: ls in LabeledSession,
        on: ls.session_id == s.id,
        left_join: si in SessionInsight,
        as: :session_insight,
        on: si.id == ls.session_insight_id,
        where:
          r.derived_session_id in ^derived or
            (is_nil(r.derived_session_id) and r.session_id in ^pending),
        distinct: true,
        select: {
          r.derived_session_id,
          r.session_id,
          %{
            project_id: r.project_id,
            key_id: r.virtual_key_id,
            account_uuid: r.account_uuid,
            asserted_user: r.asserted_user,
            application: r.application_name
          }
        }
      )
      |> bound(since, filter)
      |> Repo.all()
      |> Enum.flat_map(fn {id, key, identity} ->
        case Org.resolve(identity, mapping) do
          {:principal, principal_id} ->
            principal = Map.fetch!(mapping.principals, principal_id)

            [
              {{not is_nil(id), id || key},
               %{id: principal.id, display_name: principal.display_name}}
            ]

          :unattributed ->
            []
        end
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    Enum.map(rows, fn row ->
      names =
        people
        |> Map.get({row.derived?, row.id || row.asserted_key}, [])
        |> Enum.uniq_by(& &1.id)

      Map.put(row, :people, Enum.sort_by(names, &{&1.display_name, &1.id}))
    end)
  end

  defp windowed?(%Filter{time_range: range}), do: not is_nil(range)
  defp windowed?(nil), do: false

  # The session's own one-line purpose, where the session tier has written one
  # (ADR-0034). A list of opaque ids is unscannable — this is the column that
  # says which session is which. Looked up in one query over the rows the page
  # is about to render, never per row.
  defp attach_purposes(rows) do
    ids = for %{id: id} <- rows, is_binary(id), do: id

    summaries =
      if ids == [] do
        %{}
      else
        Repo.all(
          from ls in LabeledSession,
            join: si in SessionInsight,
            on: si.id == ls.session_insight_id,
            where: type(ls.session_id, Ecto.UUID) in ^ids,
            select: {type(ls.session_id, Ecto.UUID), {si.purpose, si.work_context}}
        )
        |> Map.new()
      end

    contexts =
      if ids == [],
        do: %{},
        else:
          Repo.all(
            from lt in LabeledTurn,
              join: i in TurnInsight,
              on: i.id == lt.turn_insight_id,
              join: m in Message,
              on: m.id == lt.turn_id,
              join: a in Agent,
              on: a.id == m.agent_id,
              where: a.session_id in ^ids,
              select: {a.session_id, i.work_context}
          )
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    # The summary carries the session's resolved project; turns labeled
    # after it (or without one) add only what it does not already cover.
    Enum.map(rows, fn row ->
      {purpose, summary_context} = Map.get(summaries, row.id, {nil, nil})

      row
      |> Map.put(:purpose, purpose)
      |> Map.put(:work_context, %{
        "contexts" =>
          WorkContext.projects(
            WorkContext.for_session(summary_context, Map.get(contexts, row.id, []))
          )
      })
    end)
  end

  defp default_since, do: DateTime.add(DateTime.utc_now(), -@overview_days, :day)

  # Each row's Input is total input — uncached input plus cache reads and
  # every cache-write tier (`Ixway.Observe.UsageSQL.total_input/1`, the SQL
  # twin of `Ixway.Pricing.total_input/1`) — so the list's Input is the
  # quantity the session page's Input is (`Ixway.Observe.Billed.summary/2`),
  # not the uncached remainder a raw `input_tokens` is under Anthropic's
  # accounting. NULL when `input_tokens` was not reported, so `sum/1` skips
  # the request rather than counting a zero.

  # Both branches declare the same named bindings — `:request`, `:key`,
  # `:session`, `:session_insight` — so one `Ixway.Query.Bindings` map
  # composes onto either. The pending branch's session and insight joins can
  # never match (there is no derived session to reach them through), which
  # is the honest answer for a label clause on an unlabeled conversation:
  # SQL's NULL drops it, exactly as the derived branch would.
  defp derived_rows(since, filter) do
    from(r in RequestRecord,
      as: :request,
      join: s in Session,
      as: :session,
      on: s.id == r.derived_session_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      left_join: ls in LabeledSession,
      on: ls.session_id == s.id,
      left_join: si in SessionInsight,
      as: :session_insight,
      on: si.id == ls.session_insight_id,
      group_by: [s.id, s.asserted_key, s.tree_total_tokens],
      select: %{
        id: s.id,
        derived?: true,
        asserted_key: s.asserted_key,
        attributed: s.tree_total_tokens,
        requests: count(r.id),
        agents: count(fragment("distinct ?", r.derived_agent_id)),
        models: count(fragment("distinct ?", r.resolved_model)),
        last_at: type(max(r.requested_at), :utc_datetime_usec),
        cost_usd: sum(r.cost_usd),
        unpriced: filter(count(r.id), r.unpriced),
        input_tokens: sum(total_input(r.usage)),
        output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
        owner_ids:
          type(
            fragment(
              "array_remove(array_agg(DISTINCT CASE WHEN ? = 'personal' THEN ? END), NULL)",
              k.custody_kind,
              k.owner_user_id
            ),
            {:array, Ecto.UUID}
          )
      }
    )
    |> select_merge(^%{housekeeping_only: housekeeping_only()})
    |> bound(since, filter)
  end

  # Asserted sessions with nothing derived behind them yet. Requests carrying
  # neither identity are excluded, exactly as the old top table excluded them:
  # they belong to no conversation anyone can name.
  defp pending_rows(since, filter) do
    from(r in RequestRecord,
      as: :request,
      left_join: s in Session,
      as: :session,
      on: s.id == r.derived_session_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      left_join: ls in LabeledSession,
      on: ls.session_id == r.derived_session_id,
      left_join: si in SessionInsight,
      as: :session_insight,
      on: si.id == ls.session_insight_id,
      where: is_nil(r.derived_session_id) and not is_nil(r.session_id),
      group_by: r.session_id,
      select: %{
        id: type(^nil, Ecto.UUID),
        derived?: false,
        asserted_key: r.session_id,
        attributed: nil,
        requests: count(r.id),
        agents: count(fragment("distinct ?", r.agent_id)),
        models: count(fragment("distinct ?", r.resolved_model)),
        last_at: type(max(r.requested_at), :utc_datetime_usec),
        cost_usd: sum(r.cost_usd),
        unpriced: filter(count(r.id), r.unpriced),
        input_tokens: sum(total_input(r.usage)),
        output_tokens: sum(fragment("(?->>'output_tokens')::bigint", r.usage)),
        owner_ids:
          type(
            fragment(
              "array_remove(array_agg(DISTINCT CASE WHEN ? = 'personal' THEN ? END), NULL)",
              k.custody_kind,
              k.owner_user_id
            ),
            {:array, Ecto.UUID}
          )
      }
    )
    |> select_merge(^%{housekeeping_only: housekeeping_only()})
    |> bound(since, filter)
  end

  # The filter narrows per *request*, before the GROUP BY, so a session is
  # dropped only when nothing in it survives — a conversation that happens to
  # contain one excluded request is still a conversation.
  defp bound(query, since, filter) do
    query
    |> then(fn q -> if since, do: where(q, [request: r], r.requested_at >= ^since), else: q end)
    |> then(fn q ->
      if filter, do: Filter.Ecto.apply(q, filter, Bindings.get(:sessions)), else: q
    end)
  end

  # Postgres sums bigint as numeric, so these arrive as Decimals for what are
  # semantically integer token counts. A session none of whose requests
  # reported a count keeps nil: unknown is never a measured zero.
  defp integers(row) do
    %{
      row
      | input_tokens: known_integer(row.input_tokens),
        output_tokens: known_integer(row.output_tokens)
    }
  end

  defp known_integer(nil), do: nil
  defp known_integer(value), do: to_integer(value)

  ## Housekeeping-only sessions

  # A harness does housekeeping beside a conversation — names the thread,
  # checks what a model's reasoning controls accept — and sends it under an
  # id of its own or none at all: Codex runs a title in a temporary thread,
  # oh-my-pi strips the session from its thinking probes on purpose. Nothing
  # on the wire ties those requests to the conversation they serve, so
  # derivation rightly opens a session for each, and the list of
  # conversations fills up with them. Whether a session is nothing
  # but housekeeping is a fact about the session, so the clause asks the
  # session rather than the request: is every request in it `utility`, and
  # does none continue an earlier request's prompt?
  #
  # The second half is for a tool-less chat client. `Classify` files a chat's
  # later turns as `main` once their history carries a reply, but its first
  # turn, a capped one-shot-sized chat, and every turn classified before
  # that rule are still `utility`; once such a chat has said a second thing,
  # that turn extends the first, which no housekeeping call does.
  # ixway's own traffic is not
  # housekeeping — the extraction chip governs it, and the two chips stay
  # independent — and neither is a request with no class at all (a few rows
  # from before classification existed): a spurious row is recoverable, a
  # hidden conversation is not.

  @doc "Whether a request of this class is a client's housekeeping; `nil` (unknown) is not."
  @spec housekeeping_class?(class :: String.t() | nil) :: boolean()
  def housekeeping_class?(class), do: class == @housekeeping_class

  @doc """
  The `housekeeping_only` field of the `sessions` entity, as a computed
  clause over the `:request` binding (`Ixway.Query.Bindings`).

  A derived request is judged by its whole session; an underived one, with
  no session to ask yet, by itself. The request's own columns are tested
  first, so a request that is not housekeeping — most of them — never runs
  the subquery, and a housekeeping one probes its session through the
  `derived_session_id` index once.

  `eq`/`neq` take `true` or `false`; `exists` is always true, since every
  session either is housekeeping alone or is not.
  """
  @spec housekeeping_clause(binding :: :request, field :: atom(), op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def housekeeping_clause(:request, _field, op, value) do
    case wanted(op, value) do
      true -> dynamic(not (^beyond_housekeeping()))
      false -> beyond_housekeeping()
      :any -> dynamic(true)
      :none -> dynamic(false)
    end
  end

  defp wanted(:eq, value) when is_boolean(value), do: value
  defp wanted(:neq, value) when is_boolean(value), do: not value
  defp wanted(:exists, true), do: :any
  defp wanted(:exists, false), do: :none

  # A row's `housekeeping_only`, from the same per-request answer the clause
  # filters on: whole-session for a derived row, whichever requests another
  # clause kept, and the group's own classes for a pending one.
  defp housekeeping_only,
    do: dynamic(fragment("NOT bool_or(?)", ^beyond_housekeeping()))

  # The request, or its session, holds something other than housekeeping.
  # `IS DISTINCT FROM` so an unclassified request counts as more.
  #
  # A request that continued an earlier one is a conversation turn however
  # it was capped: linked to it (`prefix_parent_id`), or joined to its
  # session across a break that could not be differenced, by the
  # provider's id (`response_bridged`) or by a reply it replayed
  # (`content_bridged`). Two capped turns either side of a model change
  # have only the bridge between them. `session_method` is a plain column,
  # as cheap to test here as the other two. Coalesced, because an underived
  # request has none, and a NULL arm would make `NOT` of the whole clause
  # NULL rather than true.
  @bridged_methods ~w(response_bridged content_bridged)

  defp beyond_housekeeping do
    dynamic(
      [request: r],
      fragment("? IS DISTINCT FROM ?", r.request_class, ^@housekeeping_class) or
        not is_nil(r.prefix_parent_id) or
        coalesce(r.session_method, "") in ^@bridged_methods or
        exists(subquery(request_session_beyond_housekeeping()))
    )
  end

  # Requests of the request's own session that are not housekeeping — none
  # while it is underived, since NULL equals nothing.
  #
  # `OFFSET 0` is a planner fence, on purpose. Inside an OR, Postgres turns
  # a correlated EXISTS into a hashed `ANY` over the subquery's whole result:
  # one sequential scan of every request ever recorded, on a list re-read
  # every ten seconds per viewer, which the overview's recency bound exists
  # to prevent. Postgres leaves an EXISTS with an OFFSET alone, so this stays
  # an index probe per housekeeping row — and, behind the OR's cheaper arms,
  # runs for housekeeping rows only.
  defp request_session_beyond_housekeeping do
    from(c in RequestRecord,
      where: c.derived_session_id == parent_as(:request).derived_session_id,
      select: 1,
      offset: 0
    )
    |> not_housekeeping()
  end

  defp not_housekeeping(query) do
    where(
      query,
      [c],
      fragment("? IS DISTINCT FROM ?", c.request_class, ^@housekeeping_class) or
        not is_nil(c.prefix_parent_id) or
        coalesce(c.session_method, "") in ^@bridged_methods
    )
  end

  ## Turn-grain scopes

  # The session's turn-grain dimensions — a turn's label, its keywords, a
  # tool it called, a work product it produced, the prompt cluster it sits
  # in, the task text it opened with — are rows that *belong to* the
  # session, so `Ixway.Query.Bindings` binds each as `EXISTS (…)` over one
  # of the subqueries below, correlated to the overview's `:session`
  # binding (`parent_as/1`). Each takes a positive operator and its value;
  # `Ixway.Query.Filter.Ecto` supplies `NOT EXISTS` for the negatives. The
  # pending branch's `:session` is always NULL, so a label clause drops an
  # underived conversation — the honest answer for a label nothing has
  # attached yet. Every scan is bounded by the one session it is asked about.

  # Insights' own bound on how far into a boundary message the opening user
  # text can sit (`Ixway.Observe.Extract.Insights` `@boundary_scan_positions`).
  @boundary_scan_positions 8

  @doc "Labeled turns of the session whose `column` (`:activity` or `:domain`) satisfies the clause."
  @spec labeled_turn_scope(column :: :activity | :domain, op :: atom(), value :: term()) ::
          Ecto.Query.t()
  def labeled_turn_scope(column, op, value) when column in [:activity, :domain],
    do: where(labeled_turns(), ^Filter.Ecto.clause(op, :turn_insight, column, value))

  @doc "Labeled turns of the session carrying a keyword that satisfies the clause."
  @spec keyword_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def keyword_scope(:eq, keyword),
    do: where(labeled_turns(), [turn_insight: ti], ^keyword in ti.keywords)

  def keyword_scope(:in, keywords) do
    where(
      labeled_turns(),
      [turn_insight: ti],
      fragment("? && ?", ti.keywords, type(^keywords, {:array, :string}))
    )
  end

  def keyword_scope(:exists, true),
    do: where(labeled_turns(), [turn_insight: ti], fragment("cardinality(?) > 0", ti.keywords))

  def keyword_scope(op, text) when op in [:contains, :starts_with] do
    where(
      labeled_turns(),
      [turn_insight: ti],
      fragment(
        "EXISTS (SELECT 1 FROM unnest(?) AS k WHERE k ILIKE ?)",
        ti.keywords,
        ^Filter.Ecto.pattern(op, text)
      )
    )
  end

  @doc "Tool calls of the session whose name satisfies the clause — one hop, on the call's own session id."
  @spec tool_call_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def tool_call_scope(op, value) do
    from(t in ToolCall,
      as: :tool_call,
      where: t.session_id == parent_as(:session).id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :tool_call, :tool_name, value))
  end

  @doc """
  Work products the labeler found in the session, by kind — reached through
  the label's anchor rather than the product's own `turn_id`, which a
  reingest can leave nil.
  """
  @spec work_product_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def work_product_scope(op, value) do
    from(wp in WorkProduct,
      as: :work_product,
      join: lt in LabeledTurn,
      on: lt.turn_insight_id == wp.turn_insight_id,
      join: m in Message,
      on: m.id == lt.turn_id,
      join: a in Agent,
      on: a.id == m.agent_id,
      where: a.session_id == parent_as(:session).id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :work_product, :kind, value))
  end

  @doc """
  Turns of the session assigned to a prompt cluster of the current
  fingerprint generation, by cluster index. Matches nothing when no embedder
  is configured — there is no generation to name a cluster in.
  """
  @spec cluster_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def cluster_scope(op, value) do
    case Intel.generation() do
      :off ->
        from(c in PromptCluster, where: fragment("false"), select: 1)

      generation ->
        from(c in PromptCluster,
          as: :cluster,
          join: ca in ClusterAssignment,
          on: ca.prompt_cluster_id == c.id,
          join: ft in FingerprintedTurn,
          on: ft.turn_fingerprint_id == ca.turn_fingerprint_id,
          join: m in Message,
          on: m.id == ft.turn_id,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: c.model_id == ^generation.model_id,
          where: c.model_revision == ^generation.model_revision,
          where: c.pipeline_version == ^generation.pipeline_version,
          where: a.session_id == parent_as(:session).id,
          select: 1
        )
        |> where(^Filter.Ecto.clause(op, :cluster, :cluster_index, value))
    end
  end

  @doc """
  Boundary turns of the session whose opening user text has the given
  digest (hex, as `Ixway.Observe.Extract.Insights.recurrence_groups/1`
  reports it) — the same repeated task, in this session.
  """
  @spec recurrence_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def recurrence_scope(:eq, hex), do: recurrence_scope(:in, [hex])

  def recurrence_scope(:in, hexes) do
    digests =
      for hex <- hexes, {:ok, digest} <- [Base.decode16(to_string(hex), case: :mixed)], do: digest

    where(boundary_texts(), [block: c], c.text_sha256 in ^digests)
  end

  def recurrence_scope(:exists, true), do: boundary_texts()

  def recurrence_scope(op, text) when op in [:contains, :starts_with] do
    where(
      boundary_texts(),
      [block: c],
      fragment("encode(?, 'hex') ILIKE ?", c.text_sha256, ^Filter.Ecto.pattern(op, text))
    )
  end

  defp labeled_turns do
    from(lt in LabeledTurn,
      join: ti in TurnInsight,
      as: :turn_insight,
      on: ti.id == lt.turn_insight_id,
      join: m in Message,
      on: m.id == lt.turn_id,
      join: a in Agent,
      on: a.id == m.agent_id,
      where: a.session_id == parent_as(:session).id,
      select: 1
    )
  end

  defp boundary_texts do
    from(m in Message,
      join: a in Agent,
      on: a.id == m.agent_id,
      join: mb in MessageBlock,
      on: mb.message_id == m.id,
      join: c in ContentBlock,
      as: :block,
      on: c.hash == mb.block_hash,
      where: m.turn_boundary and c.block_type == "text" and not is_nil(c.text_sha256),
      where: mb.position < @boundary_scan_positions,
      where: a.session_id == parent_as(:session).id,
      select: 1
    )
  end

  @doc """
  When a session stopped producing content, or `nil` if it still might.

  Derived, not stored, and deliberately not swept. `closed_at` looks like the
  signal but is written only lazily — as a side effect of a *later* request
  on the same asserted key arriving past the idle boundary — so a session
  that simply goes quiet is never closed. On an early deployment the
  column was populated on **0 of 3,798 rows** while 2,744 sat idle past 24
  hours, which makes `WHERE closed_at IS NOT NULL` a query that returns
  nothing forever.

  So: `closed_at` when it happens to be set, otherwise `last_seen_at` once it
  is older than `settle_after_seconds/0`.

  **That is this tier's own clock, not Identity's (ADR-0040).** ADR-0034 read
  the boundary off `Identity.idle_boundary_seconds/0` to avoid inventing a
  second number, and the instinct was right about numbers and wrong about
  questions. Identity answers *"may a new request bridge into this session, or
  does it open a fresh one?"* and is deliberately generous — 24 hours, so that
  no single day of continuous work closes a session out from under itself.
  This asks *"is this conversation over enough to summarise?"*, where waiting
  is not the safe direction but the failure: at 24 hours the unlabeled set is
  always exactly the last day's work, which is the only set a reader opens the
  dashboard for.

  It is a heuristic. `:inherited` membership ignores closure entirely, so a
  resumed conversation can grow a settled session; because the session memo
  key is content-derived, that costs one re-label rather than corruption —
  reported as a `stale` anchor by `Extract.session_anchor_findings/1`, which
  is where a window set too short shows up as a number.
  """
  @spec settled_at(session :: Session.t(), now :: DateTime.t()) :: DateTime.t() | nil
  def settled_at(session, now \\ DateTime.utc_now())

  def settled_at(%Session{closed_at: %DateTime{} = at}, _now), do: at

  def settled_at(%Session{last_seen_at: %DateTime{} = seen}, now) do
    if DateTime.diff(now, seen) > settle_after_seconds(), do: seen, else: nil
  end

  def settled_at(%Session{}, _now), do: nil

  # Well past the breaks bridging exists for — compaction, a subagent, a
  # toolset change all land seconds to minutes apart — and well short of "the
  # reader has stopped caring". A guess about usage patterns, like the
  # boundary it was split from, and `mix ixway.audit` is where tuning starts.
  @default_settle_after_seconds 30 * 60

  @doc """
  How long a session must be quiet before it counts as finished (ADR-0040).

  Separate from `Identity.idle_boundary_seconds/0` on purpose: that governs
  whether a request *continues* a conversation, this whether a conversation
  can be *described*.
  """
  @spec settle_after_seconds() :: pos_integer()
  def settle_after_seconds do
    case Settings.resolve("sessions.settle_after_seconds") do
      {:ok, %{source: source, value: value}} when source in [:environment, :store] ->
        value

      _default ->
        Application.get_env(:ixway, __MODULE__, [])
        |> Keyword.get(:settle_after_seconds, @default_settle_after_seconds)
    end
  end

  @doc "Whether `settled_at/2` returns an instant — the session tier's gate."
  @spec settled?(session :: Session.t(), now :: DateTime.t()) :: boolean()
  def settled?(session, now \\ DateTime.utc_now()), do: settled_at(session, now) != nil

  @doc """
  How many requests this session has, filters aside.

  The denominator a filtered page needs: "41 of 314" is a different statement
  from "41", and the second one leaves a reader unable to tell a narrow filter
  from a quiet session.
  """
  @spec request_count(session_id :: Ecto.UUID.t()) :: non_neg_integer()
  def request_count(session_id) do
    Repo.one(
      from r in "gateway_requests",
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        select: count(r.id)
    ) || 0
  end

  @doc """
  `request_count/1` and what those requests cost, in one pass over the same
  rows — what a session's header states, filters aside.

  `cost_usd` sums the priced requests and is `nil` when none was priced;
  `unpriced` counts the requests no price matched. The sum leaves those out
  rather than reading them as free, so a caller states the count beside it
  — a total with unpriced requests under it is partial, not whole.
  """
  @spec totals(session_id :: Ecto.UUID.t()) :: %{
          requests: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer()
        }
  def totals(session_id) do
    query =
      from r in RequestRecord,
        where: r.derived_session_id == ^session_id,
        select: %{
          requests: count(r.id),
          cost_usd: sum(r.cost_usd),
          unpriced: filter(count(r.id), r.unpriced)
        }

    # Tagged so a page's test can count when it reads this — the session page
    # promises once per load, never per tab switch.
    Repo.one(query, telemetry_options: [session_totals: true])
  end

  @doc """
  Every request in a session, on a wall clock, in agent lanes.

  This is the other half of a session and it is **not** the accretion tree
  re-weighted. The tree stores each unique block once — that is what makes it
  O(n) — so a block has no duration: it was sent in forty requests over twenty
  minutes. Time is a property of requests, and requests are what this returns.

  Two things fall out of that which the tree cannot show at all. Requests
  **overlap**: on the reference session 314 requests hold 3574 seconds of
  upstream work inside 1051 seconds of wall clock, nine of them in flight at
  the peak. And `utility` calls — 28% of that session's requests — are 14% of
  its tokens and 5% of its time, so they are nearly invisible on the tree and
  a constant drumbeat here.

  Lanes are main agents first, then subagents by when they started, then one
  trailing lane for requests that accreted to no agent at all.
  """
  @spec timeline(session_id :: Ecto.UUID.t()) :: map()
  def timeline(session_id) do
    requests =
      Repo.all(
        from r in "gateway_requests",
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          order_by: [asc: r.requested_at],
          select: %{
            id: type(r.id, Ecto.UUID),
            agent_id: type(r.derived_agent_id, Ecto.UUID),
            class: r.request_class,
            status: r.status,
            model: r.resolved_model,
            # `type/2` on all three: this is a schemaless query, so without it
            # Postgres' `timestamp` comes back as `NaiveDateTime` and every
            # `DateTime` call downstream raises on a shape that looks right.
            requested_at: type(r.requested_at, :utc_datetime_usec),
            first_byte_at: type(r.first_byte_at, :utc_datetime_usec),
            completed_at: type(r.completed_at, :utc_datetime_usec),
            input_tokens: r.total_input_tokens,
            output_tokens: type(fragment("(? ->> 'output_tokens')::int", r.usage), :integer),
            inflight: r.inflight_at_dispatch
          }
      )

    %{
      requests: requests,
      lanes: lanes(session_id, requests),
      peak: peak_concurrency(requests)
    }
  end

  @doc """
  What each of a session's requests cost, keyed by request id.

  A request no price matched is `nil`, never zero (UNPRICED is absence): the
  replay draws it as a dash and leaves it out of every running total.
  """
  @spec request_costs(session_id :: Ecto.UUID.t()) :: %{Ecto.UUID.t() => Decimal.t() | nil}
  def request_costs(session_id) do
    Repo.all(
      from r in "gateway_requests",
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        select: {type(r.id, Ecto.UUID), r.cost_usd, r.unpriced}
    )
    |> Map.new(fn
      {id, _cost, true} -> {id, nil}
      {id, cost, _unpriced} -> {id, cost}
    end)
  end

  @doc """
  How each of a session's requests was routed, keyed by request id: what the
  client asked for, the intent and strategy that decided, and every attempt
  the gateway made before one relayed.

  Read from `routing_decision`, but never the whole of it: a strategy's
  replay can carry hundreds of kilobytes of scores per request, and a
  `connect_error`'s reason is a rendered exception that can hold the request
  body. So each attempt is reduced in the query to its model, its outcome
  kind, its HTTP status, and its reason only when that is a short code
  (`codex_account_unavailable`, `missing_credential`). A request routed
  before decisions were recorded has none and is absent.
  """
  @spec routes(session_id :: Ecto.UUID.t()) :: %{Ecto.UUID.t() => map()}
  def routes(session_id) do
    Repo.all(
      from r in "gateway_requests",
        where:
          type(r.derived_session_id, Ecto.UUID) == ^session_id and
            not is_nil(r.routing_decision),
        select: %{
          id: type(r.id, Ecto.UUID),
          requested: r.requested_model,
          intent: fragment("?->>'intent'", r.routing_decision),
          reason: fragment("?->>'reason'", r.routing_decision),
          strategy: fragment("?->'strategy'->>'module'", r.routing_decision),
          mode: fragment("?->'strategy'->>'mode'", r.routing_decision),
          fallback?:
            fragment(
              "coalesce(?->'fallback', 'null'::jsonb) <> 'null'::jsonb",
              r.routing_decision
            ),
          attempts:
            fragment(
              """
              (SELECT coalesce(jsonb_agg(jsonb_build_array(
                 a->'target'->>'model',
                 coalesce(a->'outcome'->>'kind', ltrim(a->>'outcome', ':')),
                 a->'outcome'->>'http_status',
                 CASE WHEN (a->'outcome'->>'reason') ~ '^[a-z0-9_]{1,48}$'
                      THEN a->'outcome'->>'reason' END)), '[]'::jsonb)
               FROM jsonb_array_elements(coalesce(?->'attempts', '[]'::jsonb)) AS a)
              """,
              r.routing_decision
            )
        }
    )
    |> Map.new(&{&1.id, Map.delete(&1, :id)})
  end

  @doc """
  What each of a session's requests produced, by kind, keyed by request id:
  reasoning tokens as the provider reported them, and the output tokens that
  went into text and into tool calls, from the response's stored blocks.

  Together with a request's timing this is how the replay splits a
  response's generation into reasoning, writing to the person and composing
  tool calls. A block counted by the local tokenizer contributes its count;
  one that was not contributes its characters divided by four, the same
  estimate the attribution tier falls back to. A request with no output walk
  contributes reasoning only.
  """
  @spec output_profile(session_id :: Ecto.UUID.t()) :: %{
          Ecto.UUID.t() => %{reasoning: non_neg_integer(), text: number(), tool: number()}
        }
  def output_profile(session_id) do
    reasoning =
      Repo.all(
        from r in "gateway_requests",
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
          select:
            {type(r.id, Ecto.UUID),
             type(fragment("coalesce((?->>'reasoning_tokens')::int, 0)", r.usage), :integer)}
      )

    blocks =
      Repo.all(
        from rb in RequestBlock,
          join: cb in ContentBlock,
          on: cb.hash == rb.block_hash,
          join: r in "gateway_requests",
          on: r.id == type(rb.gateway_request_id, :binary_id),
          where:
            type(r.derived_session_id, Ecto.UUID) == ^session_id and rb.direction == "output",
          group_by: [rb.gateway_request_id, cb.block_type],
          select:
            {type(rb.gateway_request_id, Ecto.UUID), cb.block_type,
             sum(fragment("coalesce(?, ? / 4, 0)", cb.token_len, cb.char_len))}
      )
      |> Enum.group_by(&elem(&1, 0), fn {_id, type, tokens} -> {type, to_integer(tokens)} end)

    Map.new(reasoning, fn {id, reasoning_tokens} ->
      kinds = Map.new(Map.get(blocks, id, []))

      {id,
       %{
         reasoning: reasoning_tokens,
         text: Map.get(kinds, "text", 0),
         tool: Map.get(kinds, "tool_use", 0)
       }}
    end)
  end

  # Agents are ordered by `first_seen_at`, which was not always worth
  # trusting: accretion once stamped both ends of the span at creation and
  # never advanced either, so every agent in every database read as an instant.
  defp lanes(session_id, requests) do
    agents =
      Repo.all(
        from a in Agent,
          where: a.session_id == ^session_id,
          select: %{
            id: type(a.id, Ecto.UUID),
            kind: a.kind,
            first_seen_at: a.first_seen_at,
            last_seen_at: a.last_seen_at
          }
      )
      # On the clock: a tuple holding the DateTime itself compares
      # structurally, where `microsecond` sorts before `minute`.
      |> Enum.sort_by(&{&1.kind != "main", seen_us(&1.first_seen_at)})

    counted =
      Enum.map(agents, fn agent ->
        Map.put(agent, :requests, Enum.count(requests, &(&1.agent_id == agent.id)))
      end)

    # Most requests in most sessions never accrete — utility calls, probes,
    # anything out of thread. A lane that says so beats dropping them.
    case Enum.count(requests, &is_nil(&1.agent_id)) do
      0 -> counted
      n -> counted ++ [%{id: nil, kind: "unattributed", requests: n}]
    end
  end

  defp seen_us(nil), do: 0
  defp seen_us(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  # The most requests this session ever had in flight at once. Computed by
  # sweeping starts and ends rather than by comparing every pair, so a session
  # with thousands of requests stays linear after the sort.
  defp peak_concurrency(requests) do
    requests
    |> Enum.flat_map(fn r ->
      case r.completed_at do
        nil ->
          []

        done ->
          [
            {DateTime.to_unix(r.requested_at, :microsecond), 1},
            {DateTime.to_unix(done, :microsecond), -1}
          ]
      end
    end)
    # Sorted on integers rather than with a `DateTime` sorter, because the
    # sorter would be handed the whole `{at, delta}` tuple and raise. Ends come
    # before starts at equal timestamps: a request that finished exactly as
    # another began was never concurrent with it.
    |> Enum.sort()
    |> Enum.reduce({0, 0}, fn {_at, delta}, {open, peak} ->
      open = open + delta
      {open, max(open, peak)}
    end)
    |> elem(1)
  end

  defp percentage(_part, 0), do: 0.0
  defp percentage(part, whole), do: Float.round(part / whole * 100, 1)

  defp depth_of(sort_key), do: sort_key |> String.split(".") |> length() |> Kernel.-(1)
end
