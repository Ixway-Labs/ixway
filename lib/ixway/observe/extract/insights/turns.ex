defmodule Ixway.Observe.Extract.Insights.Turns do
  @moduledoc "Scopes, label coverage and serving-request evidence for stored and ephemeral turns."

  import Ecto.Query

  alias Ixway.Intel
  alias Ixway.Intel.{ClusterAssignment, FingerprintedTurn, PromptCluster}

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    Message,
    MessageBlock,
    RequestRecord,
    Session,
    ToolCall
  }

  alias Ixway.Observe.Extract.{
    Eligibility,
    LabeledRequest,
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @boundary_scan_positions 8

  # Marks the purpose reads so `SpendLiveTest`'s fold-not-query guard can
  # recognize them, the same seam `Composition.spend/1` uses. They are a
  # sanctioned ledger read for the same reason: ADR-0034 holds that
  # LLM-derived labels must not be folded into `spend_rollups`, because a
  # folded label's staleness stops being detectable — which is exactly what
  # `taxonomy_version` on every row buys. So this is queried, deliberately.
  @purpose_telemetry [telemetry_options: [purpose_spend: true]]

  @doc "Selects bounded opening text prefixes and excludes tool continuations."
  @spec boundary_text_query(prefix_bytes :: pos_integer()) :: Ecto.Query.t()
  def boundary_text_query(prefix_bytes) do
    from(m in Message,
      as: :boundary,
      join: a in Agent,
      on: a.id == m.agent_id,
      join: mb in MessageBlock,
      on: mb.message_id == m.id,
      join: c in ContentBlock,
      on: c.hash == mb.block_hash,
      left_join: r in RequestRecord,
      on: r.id == m.first_request_id,
      where: m.turn_boundary and c.block_type == "text" and not is_nil(c.text_sha256),
      where: mb.position < @boundary_scan_positions,
      # A user message that also returns a tool result continues the
      # assistant's loop: its text is a loaded skill's body, a reminder or
      # an interjection, never the request that opened the task.
      where: not exists(continuation_results()),
      order_by: [asc: m.id, asc: mb.position],
      select: %{
        turn_id: type(m.id, Ecto.UUID),
        session_id: type(a.session_id, Ecto.UUID),
        sha: c.text_sha256,
        # A byte prefix, never the block: the reminder marker sits at the
        # start and the sample is 120 chars, while the boundary blocks of a
        # real plane total tens of megabytes. Not extracted server-side —
        # Postgres' jsonb refuses the NUL escapes real captured
        # traffic contains — so `block_text/1` finishes the job leniently.
        prefix: fragment("substring(? from 1 for ?)", c.content, ^prefix_bytes),
        byte_len: c.byte_len,
        at: type(coalesce(r.requested_at, m.inserted_at), :utc_datetime_usec),
        identity: %{
          project_id: r.project_id,
          key_id: r.virtual_key_id,
          account_uuid: r.account_uuid,
          asserted_user: r.asserted_user,
          application: r.application_name
        }
      }
    )
  end

  defp continuation_results do
    from(x in MessageBlock,
      join: y in ContentBlock,
      on: y.hash == x.block_hash,
      where: x.message_id == parent_as(:boundary).id and y.block_type == "tool_result",
      select: 1
    )
  end

  @doc "Tags request placement reads so callers can count the cost of refreshing a view."
  @spec purpose_telemetry() :: keyword()
  def purpose_telemetry, do: @purpose_telemetry

  # `:filter` (a `%Filter{}`, its time range included) or `:since`; the
  # request join is tagged `as: :request` in every query that takes this.
  # A key clause binds to the key's *name*, so the key row is joined on
  # demand — only when the filter names one, so the unfiltered read pays
  # for no join it does not use.
  @doc "Applies a request filter or a lower time bound to the named request binding."
  @spec scope(query :: Ecto.Query.t(), opts :: keyword()) :: Ecto.Query.t()
  def scope(query, opts) do
    case Keyword.get(opts, :filter) do
      %Filter{} = filter ->
        query
        |> join_key_if_named(filter)
        |> Filter.Ecto.apply(filter, request_bindings(filter))

      nil ->
        where(query, ^since_filter(Keyword.get(opts, :since)))
    end
  end

  # The Workforce page scopes these readers with a `:requests` filter, the
  # Insights page with a `:sessions` one whose label dimensions reach a
  # request through what it served (`Ixway.Query.Bindings`).
  defp request_bindings(%Filter{entity: :sessions}), do: Bindings.get(:insight_requests)
  defp request_bindings(%Filter{}), do: Bindings.get(:insights)

  @doc """
  Whether a filter narrows nothing a reader would notice: no clause and no
  bound — the Insights page's default, which reads exactly as it did before
  it had a filter.
  """
  @spec unscoped?(filter :: Filter.t() | nil) :: boolean()
  def unscoped?(nil), do: true

  def unscoped?(%Filter{} = filter),
    do: Filter.clauses(filter) == [] and Filter.time_bounds(filter) == {nil, nil}

  defp join_key_if_named(query, filter) do
    if :key in Filter.fields(filter) and not has_named_binding?(query, :key),
      do: join(query, :left, [request: r], k in assoc(r, :virtual_key), as: :key),
      else: query
  end

  defp since_filter(nil), do: true

  # Named binding, not positional: the three queries that take this filter
  # started from different schemas (`RequestRecord` in one, `RequestMessage` in
  # the others), so `[r]` meant `request_messages.requested_at` in two of them
  # — a column that does not exist. Each tags its request join `as: :request`.
  defp since_filter(since), do: dynamic([request: r], r.requested_at >= ^since)

  # One definition of "a conversation", used by the coverage header and the
  # archetype rollup alike. A session that cost money is a conversation
  # whether or not accretion produced boundary messages for it — counting via
  # the accretion path instead reported 235 where this reports 242, and two
  # numbers for one word on one page is how a reader stops trusting both.
  @doc "Selects distinct sessions with at least one eligible request for coverage and spend."
  @spec conversational_sessions_query(opts :: keyword()) :: Ecto.Query.t()
  def conversational_sessions_query(opts) do
    from(r in RequestRecord,
      as: :request,
      where:
        not is_nil(r.derived_session_id) and
          r.request_class not in ^Eligibility.excluded_classes(),
      distinct: true,
      select: %{session_id: r.derived_session_id}
    )
    |> scope(opts)
  end

  # -- the turns index --------------------------------------------------------

  # `/turns` reads at most this many rows, newest first, and sorts them in
  # the page: "the most expensive of the 500 most recent" is stated in the
  # heading, the way `/sessions` states its cap.
  @turns_limit 500

  # A turn no serving request billed: no tokens, and input and output stay
  # nil — unknown — until a serving request reports them.
  @no_billing %{tokens: 0, input_tokens: nil, output_tokens: nil, cost_usd: nil, unpriced: 0}

  @typedoc """
  One row of `/turns`: a labeled turn, where it sits, and what the requests
  serving it were billed. `cost_usd` is nil when nothing priced — UNPRICED
  is never $0 — and `unpriced` counts the serving requests it is missing.
  """
  @type turn_row :: %{
          turn_id: Ecto.UUID.t(),
          turn_insight_id: Ecto.UUID.t(),
          seq: non_neg_integer(),
          summary: String.t(),
          activity: String.t(),
          domain: String.t(),
          keywords: [String.t()],
          session_id: Ecto.UUID.t(),
          asserted_key: String.t() | nil,
          purpose: String.t() | nil,
          started_at: DateTime.t(),
          tokens: non_neg_integer(),
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer(),
          products: non_neg_integer()
        }

  @doc """
  Labeled turns under a `%Filter{}` on the `:turns` bindings
  (`Ixway.Query.Bindings`), newest first, capped at `limit:` (at most
  #{@turns_limit}). The label columns are the turn's own; key, model,
  backend, person, unit and the window bind to the request that opened
  the turn (`messages.first_request_id`); tokens and cost are what the
  requests *serving* the turn were billed (`by_request/2`'s rule), and
  `products` counts the labeler's work products anchored to its insight.

  `input_tokens` is Input — total input, uncached plus cache reads and
  writes (`Ixway.Pricing.total_input/1`, stored per request as
  `total_input_tokens`) — and `output_tokens` is Output, each summed over
  the serving requests that reported it and nil when none did. `tokens` is
  their billed sum, counting an unreported side as nothing.
  """
  @spec turns(filter :: Filter.t(), opts :: [limit: pos_integer()]) :: [turn_row()]
  def turns(%Filter{} = filter, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @turns_limit) |> min(@turns_limit)

    rows =
      turns_query()
      |> Filter.Ecto.apply(filter, Bindings.get(:turns))
      |> order_by([request: r, message: m], desc: r.requested_at, desc: m.seq)
      |> limit(^limit)
      |> select(
        [labeled_turn: lt, turn_insight: ti, message: m, agent: a, session: s, request: r],
        %{
          turn_id: type(lt.turn_id, Ecto.UUID),
          turn_insight_id: type(ti.id, Ecto.UUID),
          seq: m.seq,
          work_context: ti.work_context,
          summary: ti.summary,
          activity: ti.activity,
          domain: ti.domain,
          keywords: ti.keywords,
          session_id: type(a.session_id, Ecto.UUID),
          asserted_key: s.asserted_key,
          started_at: r.requested_at
        }
      )
      |> Repo.all()

    session_ids = rows |> Enum.map(& &1.session_id) |> Enum.uniq()
    billing = turn_billing(Enum.map(rows, & &1.turn_id), session_ids)
    products = products_by_insight(Enum.map(rows, & &1.turn_insight_id))
    purposes = purposes_by_session(session_ids)

    Enum.map(rows, fn row ->
      billed = Map.get(billing, row.turn_id, @no_billing)

      row
      |> Map.merge(billed)
      |> Map.put(:products, Map.get(products, row.turn_insight_id, 0))
      |> Map.put(:purpose, Map.get(purposes, row.session_id))
    end)
  end

  @doc """
  The coverage line for `/turns`: every conversational turn whose opening
  request falls under the filter, and how many of those carry a label —
  stated the way `/insights` states it, so a short list reads as coverage
  rather than as the whole population.
  """
  @spec turn_coverage(filter :: Filter.t()) :: %{
          turns: non_neg_integer(),
          labeled: non_neg_integer()
        }
  def turn_coverage(%Filter{} = filter) do
    from(m in Message,
      as: :message,
      join: a in Agent,
      as: :agent,
      on: a.id == m.agent_id,
      join: s in Session,
      as: :session,
      on: s.id == a.session_id,
      join: r in RequestRecord,
      as: :request,
      on: r.id == m.first_request_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      left_join: lt in LabeledTurn,
      as: :labeled_turn,
      on: lt.turn_id == m.id,
      left_join: ti in TurnInsight,
      as: :turn_insight,
      on: ti.id == lt.turn_insight_id,
      where: m.turn_boundary and r.request_class not in ^Eligibility.excluded_classes(),
      select: %{turns: count(m.id), labeled: count(lt.id)}
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:turns))
    |> Repo.one()
  end

  # The same six bindings the coverage query declares, inner-joined: a row
  # is a label, so the request that opened its turn is always there.
  defp turns_query do
    from(lt in LabeledTurn,
      as: :labeled_turn,
      join: ti in TurnInsight,
      as: :turn_insight,
      on: ti.id == lt.turn_insight_id,
      join: m in Message,
      as: :message,
      on: m.id == lt.turn_id,
      join: a in Agent,
      as: :agent,
      on: a.id == m.agent_id,
      join: s in Session,
      as: :session,
      on: s.id == a.session_id,
      join: r in RequestRecord,
      as: :request,
      on: r.id == m.first_request_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key
    )
  end

  defp products_by_insight([]), do: %{}

  defp products_by_insight(insight_ids) do
    Repo.all(
      from wp in WorkProduct,
        where: type(wp.turn_insight_id, Ecto.UUID) in ^insight_ids,
        group_by: wp.turn_insight_id,
        select: {type(wp.turn_insight_id, Ecto.UUID), count(wp.id)}
    )
    |> Map.new()
  end

  defp purposes_by_session([]), do: %{}

  defp purposes_by_session(session_ids) do
    Repo.all(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        where: type(ls.session_id, Ecto.UUID) in ^session_ids,
        select: {type(ls.session_id, Ecto.UUID), si.purpose}
    )
    |> Map.new()
  end

  ## The turn's own dimensions (`Ixway.Query.Bindings`, `:turns`)

  @doc """
  The `keyword` clause over the insight's keyword array, for every
  operator a string field admits — a computed binding, since the keywords
  are one column holding many values.
  """
  @spec keyword_clause(binding :: atom(), field :: :keyword, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def keyword_clause(binding, :keyword, :eq, keyword),
    do: dynamic([{^binding, ti}], ^keyword in ti.keywords)

  def keyword_clause(binding, field, :neq, keyword),
    do: dynamic(not (^keyword_clause(binding, field, :eq, keyword)))

  def keyword_clause(binding, :keyword, :in, keywords) do
    dynamic(
      [{^binding, ti}],
      fragment("? && ?", ti.keywords, type(^keywords, {:array, :string}))
    )
  end

  def keyword_clause(binding, field, :nin, keywords),
    do: dynamic(not (^keyword_clause(binding, field, :in, keywords)))

  def keyword_clause(binding, :keyword, :exists, true),
    do: dynamic([{^binding, ti}], fragment("cardinality(?) > 0", ti.keywords))

  def keyword_clause(binding, field, :exists, false),
    do: dynamic(not (^keyword_clause(binding, field, :exists, true)))

  def keyword_clause(binding, :keyword, op, text) when op in [:contains, :starts_with] do
    dynamic(
      [{^binding, ti}],
      fragment(
        "EXISTS (SELECT 1 FROM unnest(?) AS k WHERE k ILIKE ?)",
        ti.keywords,
        ^Filter.Ecto.pattern(op, text)
      )
    )
  end

  @doc "Work products anchored to the turn's insight, by kind."
  @spec turn_product_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def turn_product_scope(op, value) do
    from(wp in WorkProduct,
      as: :work_product,
      where: wp.turn_insight_id == parent_as(:turn_insight).id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :work_product, :kind, value))
  end

  @doc "Tool calls whose use message sits in the turn, by tool name."
  @spec turn_tool_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def turn_tool_scope(op, value) do
    from(t in ToolCall,
      as: :tool_call,
      join: m in Message,
      on: m.id == t.use_message_id,
      where: m.turn_id == parent_as(:labeled_turn).turn_id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :tool_call, :tool_name, value))
  end

  @doc """
  The turn's prompt cluster in the current fingerprint generation, by
  cluster index. Matches nothing without an embedder — there is no
  generation to name a cluster in.
  """
  @spec turn_cluster_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def turn_cluster_scope(op, value) do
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
          where: c.model_id == ^generation.model_id,
          where: c.model_revision == ^generation.model_revision,
          where: c.pipeline_version == ^generation.pipeline_version,
          where: ft.turn_id == parent_as(:labeled_turn).turn_id,
          select: 1
        )
        |> where(^Filter.Ecto.clause(op, :cluster, :cluster_index, value))
    end
  end

  @doc """
  The turn's opening user text by digest (hex, as `recurrence_groups/1`
  reports it). The scan is the boundary message's own leading blocks, the
  same bound `boundary_texts/0` reads; the reminder rule cannot run in SQL,
  so a boundary whose leading block is a harness marker matches by that
  marker's digest — never by the task text behind it.
  """
  @spec turn_recurrence_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def turn_recurrence_scope(:eq, hex), do: turn_recurrence_scope(:in, [hex])

  def turn_recurrence_scope(:in, hexes) do
    digests =
      for hex <- hexes, {:ok, digest} <- [Base.decode16(to_string(hex), case: :mixed)], do: digest

    where(turn_boundary_texts(), [block: c], c.text_sha256 in ^digests)
  end

  def turn_recurrence_scope(:exists, true), do: turn_boundary_texts()

  def turn_recurrence_scope(op, text) when op in [:contains, :starts_with] do
    where(
      turn_boundary_texts(),
      [block: c],
      fragment("encode(?, 'hex') ILIKE ?", c.text_sha256, ^Filter.Ecto.pattern(op, text))
    )
  end

  defp turn_boundary_texts do
    from(mb in MessageBlock,
      join: c in ContentBlock,
      as: :block,
      on: c.hash == mb.block_hash,
      where: mb.message_id == parent_as(:labeled_turn).turn_id,
      where: c.block_type == "text" and not is_nil(c.text_sha256),
      where: mb.position < @boundary_scan_positions,
      select: 1
    )
  end

  # Stored turns and how many of them carry a label, from one row set so the
  # second is a subset of the first. A turn is counted with the request that
  # opened it: the one that minted its boundary (ADR-0144 — no per-request
  # thread copy to join). `labeled_turns.turn_id` is unique, so the second
  # count is a count of turns, never of labels.
  @doc "Counts stored turns and their labeled subset under the same request scope."
  @spec stored_turn_coverage(opts :: keyword()) :: {non_neg_integer(), non_neg_integer()}
  def stored_turn_coverage(opts) do
    excluded = Eligibility.excluded_classes()

    Repo.one(
      from(m in Message,
        join: r in RequestRecord,
        as: :request,
        on: r.id == m.first_request_id,
        left_join: lt in LabeledTurn,
        on: lt.turn_id == m.id,
        where: m.turn_boundary and r.request_class not in ^excluded,
        select: {count(m.id, :distinct), count(lt.turn_id, :distinct)}
      )
      |> scope(opts)
    )
  end

  # The ephemeral tier's coverage where no stored turn exists, as a Postgres
  # fact rather than a live counter. `ixway_extract_ephemeral_turns_total`
  # still says what the tier *offered*, which a database cannot; this says
  # what it landed.
  #
  # Only requests with no serving turn: where a thread was minted, the label
  # is pinned to the stored turn (ADR-0278) and `stored_turn_coverage/1` has
  # already counted it. Before that pin existed this added every anchor on
  # the plane on top of the stored count, unscoped — one agent's month read
  # "labels 6065.5%" on an early deployment.
  #
  # Distinct labels per session rather than anchor rows, for the reason
  # `ephemeral_facts/1` gives — a tool loop anchors one label from every
  # request of the turn after it. `observed` anchors are left out: they are
  # provisional snapshots of a turn still calling tools, and one turn can
  # leave several.
  @doc "Counts closed, labeled turns with no stored serving boundary."
  @spec unstored_labeled_turns(opts :: keyword()) :: non_neg_integer()
  def unstored_labeled_turns(opts) do
    excluded = Eligibility.excluded_classes()

    Repo.one(
      from(lr in LabeledRequest,
        join: r in RequestRecord,
        as: :request,
        on: r.id == lr.gateway_request_id,
        where:
          is_nil(r.serving_turn_id) and not is_nil(r.derived_session_id) and
            r.request_class not in ^excluded and lr.boundary in ["closed", "finished"],
        select: count(fragment("distinct (?, ?)", r.derived_session_id, lr.turn_insight_id))
      )
      |> scope(opts)
    ) || 0
  end

  # -- the ephemeral tier's runs ----------------------------------------------

  # Segments a session's requests into runs of one recorded label; run `i` was
  # serving the turn run `i+1` closed. See "Placing a request on the ephemeral
  # tier" in Ixway.Observe.Extract.Insights for why that holds and where it does not.
  @doc "Groups requests by session and the consecutive labels they closed."
  @spec ephemeral_runs(opts :: keyword()) :: [%{session_id: Ecto.UUID.t(), runs: [map()]}]
  def ephemeral_runs(opts) do
    if Repo.exists?(LabeledRequest) do
      opts |> ephemeral_rows() |> Enum.chunk_by(& &1.session_id) |> Enum.map(&segment/1)
    else
      []
    end
  end

  defp ephemeral_rows(opts) do
    Repo.all(
      from(r in RequestRecord,
        as: :request,
        # Runs are segmented by the turn each request *closed*; a turn its
        # response finished (ADR-0282) is the serving turn itself, not the
        # evidence the segmentation reads.
        left_join: lr in LabeledRequest,
        on: lr.gateway_request_id == r.id and lr.boundary == "closed",
        left_join: ti in TurnInsight,
        on: ti.id == lr.turn_insight_id,
        where: not is_nil(r.derived_session_id),
        where: ^since_filter(Keyword.get(opts, :since)),
        where: ^ephemeral_session_filter(Keyword.get(opts, :session_id)),
        where: ^ephemeral_sessions_filter(Keyword.get(opts, :session_ids)),
        order_by: [asc: r.derived_session_id, asc: r.requested_at, asc: r.id],
        select: %{
          request_id: type(r.id, Ecto.UUID),
          session_id: type(r.derived_session_id, Ecto.UUID),
          request_class: r.request_class,
          serving_turn_id: r.serving_turn_id,
          requested_at: r.requested_at,
          completed_at: r.completed_at,
          billed:
            coalesce(r.total_input_tokens, 0) +
              coalesce(fragment("(? ->> 'output_tokens')::bigint", r.usage), 0),
          insight_id: type(ti.id, Ecto.UUID),
          work_context: ti.work_context,
          topics: ti.topics,
          summary: ti.summary,
          activity: ti.activity,
          domain: ti.domain,
          keywords: ti.keywords
        }
      ),
      @purpose_telemetry
    )
  end

  # One session's requests into runs. A row with no label joins the run in
  # progress; a labeled row that names a different turn starts a new one.
  defp segment(rows) do
    session_id = rows |> List.first() |> Map.fetch!(:session_id)
    {auxiliary, rows} = Enum.split_with(rows, &(&1.request_class in ["utility", "compaction"]))
    rows = Enum.reject(rows, &(&1.request_class in Eligibility.self_traffic_classes()))

    runs =
      Enum.reduce(rows, [], fn row, runs ->
        case runs do
          [%{insight_id: current} = run | rest]
          when is_nil(row.insight_id) or row.insight_id == current ->
            [%{run | rows: [row | run.rows]} | rest]

          runs ->
            [%{insight_id: row.insight_id, closed: label_of(row), rows: [row]} | runs]
        end
      end)
      |> Enum.map(&%{&1 | rows: Enum.reverse(&1.rows)})
      |> Enum.reverse()

    auxiliary_runs =
      Enum.map(auxiliary, fn row ->
        %{insight_id: row.insight_id, closed: label_of(row), rows: [row], auxiliary?: true}
      end)

    %{session_id: session_id, runs: runs ++ auxiliary_runs}
  end

  defp label_of(%{insight_id: nil}), do: nil

  defp label_of(row),
    do: Map.take(row, [:insight_id, :summary, :activity, :domain, :keywords, :work_context])

  # Each run paired with the label of the turn it was serving — the next run's.
  @doc "Pairs each request run with the turn label it served, in time order."
  @spec serving_runs(session :: %{required(:runs) => [map()]}) :: [{map(), map()}]
  def serving_runs(%{runs: runs}) do
    {auxiliary, runs} = Enum.split_with(runs, &Map.get(&1, :auxiliary?, false))

    ordinary =
      runs
      |> Enum.zip(Enum.drop(runs, 1))
      |> Enum.flat_map(fn
        {_run, %{closed: nil}} -> []
        {run, %{closed: label}} -> [{run, label}]
      end)

    own = for %{closed: label} = run <- auxiliary, not is_nil(label), do: {run, label}
    Enum.sort_by(ordinary ++ own, fn {run, _} -> hd(run.rows).requested_at end, DateTime)
  end

  # -- labeled-turn facts ----------------------------------------------------

  # One row per *anchored* turn, from both grains: `labeled_turns` (ADR-0033),
  # where the anchor is per turn and the label per digest, and
  # `labeled_requests` (ADR-0073), where a deployment retaining nothing has no
  # `messages` row and the ledger row stands in.
  #
  # Unioned rather than chosen between, because a deployment can run both —
  # capture on for one key, off for another. Overlap is the *normal* shape on
  # a capturing key with the tier on, and dedupes on `{session, label}` in
  # favour of the stored row, which knows the turn and its position.
  @doc "Combines stored and ephemeral labels, preferring the stored position for overlapping turns."
  @spec facts(opts :: keyword()) :: [map()]
  def facts(opts) do
    stored = stored_facts(opts)
    seen = MapSet.new(stored, &{&1.session_id, &1.insight_id})

    stored ++
      Enum.reject(ephemeral_facts(opts), &MapSet.member?(seen, {&1.session_id, &1.insight_id}))
  end

  defp stored_facts(opts) do
    Repo.all(
      from(lt in LabeledTurn,
        join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        join: m in Message,
        on: m.id == lt.turn_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        where: ^session_filter(Keyword.get(opts, :session_id)),
        select: %{
          turn_id: type(lt.turn_id, Ecto.UUID),
          insight_id: type(ti.id, Ecto.UUID),
          seq: m.seq,
          work_context: ti.work_context,
          topics: ti.topics,
          summary: ti.summary,
          activity: ti.activity,
          domain: ti.domain,
          keywords: ti.keywords,
          session_id: type(a.session_id, Ecto.UUID)
        }
      )
      |> facts_scope(Keyword.get(opts, :filter))
    )
  end

  defp facts_scope(query, filter) do
    if unscoped?(filter),
      do: query,
      else: where(query, [lt], lt.turn_id in subquery(turn_scope(filter)))
  end

  # One row per *served* turn, derived from the runs above rather than from
  # anchor rows: a turn spanning a tool loop is closed by every request of the
  # turn after it, so counting anchors would report a five-request loop as
  # five turns of work.
  #
  # `turn_id` is nil because there is none, and `seq` is the turn's position
  # in its session — enough for `for_session/1` to draw chips in order, and
  # never mixed with a stored `seq`, because a session carrying both is
  # deduplicated to the stored side above.
  defp ephemeral_facts(opts) do
    opts
    |> ephemeral_runs()
    |> Enum.flat_map(fn session ->
      session
      |> serving_runs()
      |> Enum.with_index(fn {_run, label}, index ->
        label
        |> Map.take([:summary, :activity, :domain, :keywords, :work_context, :topics])
        |> Map.merge(%{
          turn_id: nil,
          # A stored turn's shape: this tier keeps no work context, and a
          # reader asking for one must get nil rather than a KeyError.
          work_context: nil,
          insight_id: label.insight_id,
          seq: index,
          session_id: session.session_id,
          keywords: label.keywords || [],
          topics: label[:topics] || []
        })
      end)
    end)
  end

  defp ephemeral_session_filter(nil), do: true

  # Named, not positional, for the reason `since_filter/1` gives just above:
  # this filter outlived the query it was written against, and `[_lr, _ti, r]`
  # silently became `turn_insights.derived_session_id` — a column that does
  # not exist.
  defp ephemeral_session_filter(session_id),
    do: dynamic([request: r], type(r.derived_session_id, Ecto.UUID) == ^session_id)

  # `served_products/1`'s scope: every request of the sessions it was asked
  # about, whatever window they fell in.
  defp ephemeral_sessions_filter(nil), do: true

  defp ephemeral_sessions_filter(session_ids),
    do: dynamic([request: r], r.derived_session_id in type(^session_ids, {:array, Ecto.UUID}))

  defp session_filter(nil), do: true

  # Positional over `facts/1`'s bindings: labeled_turn, turn_insight, message,
  # agent.
  defp session_filter(session_id),
    do: dynamic([_lt, _ti, _m, a], type(a.session_id, Ecto.UUID) == ^session_id)

  # -- the Insights page's scopes --------------------------------

  @doc """
  The turn boundaries a `:sessions` filter admits — the turn grain every
  panel of `/insights` narrows through (`Ixway.Query.Bindings`
  `:insight_turns`). One row per boundary message with its label, its
  session's label and the request that opened it, every join left so an
  unlabeled turn is still a turn: a clause on a label drops it, a negative
  one keeps it, and the repeats report — which needs no label — reads the
  same scope as the mix. Selects the boundary message id.
  """
  @spec turn_scope(filter :: Filter.t()) :: Ecto.Query.t()
  def turn_scope(%Filter{} = filter) do
    from(m in Message,
      as: :turn,
      join: a in Agent,
      as: :agent,
      on: a.id == m.agent_id,
      left_join: lt in LabeledTurn,
      as: :labeled_turn,
      on: lt.turn_id == m.id,
      left_join: ti in TurnInsight,
      as: :turn_insight,
      on: ti.id == lt.turn_insight_id,
      left_join: ls in LabeledSession,
      on: ls.session_id == a.session_id,
      left_join: si in SessionInsight,
      as: :session_insight,
      on: si.id == ls.session_insight_id,
      left_join: r in RequestRecord,
      as: :request,
      on: r.id == m.first_request_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      where: m.turn_boundary,
      select: m.id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:insight_turns))
  end

  @doc "Tool calls whose use message sits in the boundary's turn, by tool name — correlated to `:turn`."
  @spec boundary_tool_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  def boundary_tool_scope(op, value) do
    from(t in ToolCall,
      as: :tool_call,
      join: m in Message,
      on: m.id == t.use_message_id,
      where: m.turn_id == parent_as(:turn).id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :tool_call, :tool_name, value))
  end

  @doc """
  The session label a request was derived into, by `column` (`:archetype`
  or `:outcome`) — correlated to `:request`. A request with no derived
  session has no label to match.
  """
  @spec request_session_scope(column :: :archetype | :outcome, op :: atom(), value :: term()) ::
          Ecto.Query.t()
  def request_session_scope(column, op, value) when column in [:archetype, :outcome] do
    from(ls in LabeledSession,
      join: si in SessionInsight,
      as: :session_insight,
      on: si.id == ls.session_insight_id,
      where: ls.session_id == parent_as(:request).derived_session_id,
      select: 1
    )
    |> where(^Filter.Ecto.clause(op, :session_insight, column, value))
  end

  @doc """
  The turn a request *served* — its highest-`seq` boundary, `by_request/2`'s
  rule — where that turn's `field` satisfies the clause; correlated to
  `:request`. Labels join left, so a `tool` clause reaches an unlabeled
  turn and a label clause does not.
  """
  @spec served_turn_scope(
          field :: :activity | :domain | :keyword | :tool | :kind,
          op :: atom(),
          value :: term()
        ) :: Ecto.Query.t()
  def served_turn_scope(field, op, value) do
    from(s in subquery(serving_pairs()),
      as: :served,
      left_join: lt in LabeledTurn,
      as: :labeled_turn,
      on: lt.turn_id == s.turn_id,
      left_join: ti in TurnInsight,
      as: :turn_insight,
      on: ti.id == lt.turn_insight_id,
      where: s.request_id == parent_as(:request).id,
      select: 1
    )
    |> where(^served_turn_clause(field, op, value))
  end

  defp served_turn_clause(column, op, value) when column in [:activity, :domain],
    do: Filter.Ecto.clause(op, :turn_insight, column, value)

  defp served_turn_clause(:keyword, op, value),
    do: keyword_clause(:turn_insight, :keyword, op, value)

  defp served_turn_clause(:kind, op, value),
    do: dynamic(exists(subquery(turn_product_scope(op, value))))

  defp served_turn_clause(:tool, op, value),
    do: dynamic(exists(subquery(turn_tool_scope(op, value))))

  # Request → the turn it served, plane-wide: the same distinct-on
  # `serving_turns/1` reads, as a subquery source.
  defp serving_pairs do
    from(r in RequestRecord,
      where: not is_nil(r.serving_turn_id),
      select: %{request_id: r.id, turn_id: r.serving_turn_id}
    )
  end

  # Tokens, cost and the unpriced tally per turn, over the same serving rule.
  @doc "Sums serving requests by turn, retaining unpriced counts and unknown meter values."
  @spec turn_billing(turn_ids :: [Ecto.UUID.t()], session_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => map()
        }
  def turn_billing([], _session_ids), do: %{}

  def turn_billing(turn_ids, session_ids) do
    turn_set = MapSet.new(turn_ids)

    serving =
      Repo.all(
        from r in RequestRecord,
          where: r.derived_session_id in ^session_ids and not is_nil(r.serving_turn_id),
          select: {type(r.id, Ecto.UUID), type(r.serving_turn_id, Ecto.UUID)}
      )
      |> Enum.filter(fn {_request_id, turn_id} -> MapSet.member?(turn_set, turn_id) end)

    billed = billed_by_request(Enum.map(serving, fn {request_id, _turn_id} -> request_id end))

    serving
    |> Enum.group_by(
      fn {_request_id, turn_id} -> turn_id end,
      fn {request_id, _turn_id} -> Map.get(billed, request_id) end
    )
    |> Map.new(fn {turn_id, requests} ->
      {turn_id,
       Enum.reduce(requests, @no_billing, fn
         nil, acc ->
           acc

         request, acc ->
           %{
             tokens: acc.tokens + (request.input_tokens || 0) + (request.output_tokens || 0),
             input_tokens: add_tokens(acc.input_tokens, request.input_tokens),
             output_tokens: add_tokens(acc.output_tokens, request.output_tokens),
             cost_usd: add_cost(acc.cost_usd, request.cost_usd),
             unpriced: acc.unpriced + if(request.unpriced, do: 1, else: 0)
           }
       end)}
    end)
  end

  @doc "Adds known prices while preserving an unknown total when no request is priced."
  @spec add_cost(total :: Decimal.t() | nil, cost :: Decimal.t() | nil) :: Decimal.t() | nil
  def add_cost(total, nil), do: total
  def add_cost(nil, amount), do: amount
  def add_cost(total, amount), do: Decimal.add(total, amount)

  # Absence is not zero: a side no serving request reported stays nil.
  defp add_tokens(total, nil), do: total
  defp add_tokens(nil, tokens), do: tokens
  defp add_tokens(total, tokens), do: total + tokens

  defp billed_by_request([]), do: %{}

  defp billed_by_request(request_ids) do
    Repo.all(
      from r in RequestRecord,
        where: r.id in ^request_ids,
        select:
          {type(r.id, Ecto.UUID),
           %{
             input_tokens: r.total_input_tokens,
             output_tokens: type(fragment("(? ->> 'output_tokens')::bigint", r.usage), :integer),
             cost_usd: r.cost_usd,
             unpriced: r.unpriced
           }}
    )
    |> Map.new()
  end
end
