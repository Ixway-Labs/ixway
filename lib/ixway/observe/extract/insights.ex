defmodule Ixway.Observe.Extract.Insights do
  @moduledoc """
  The insights read side: what the labels and detector rows add up to
  (ADR-0030's L2) — recurrence, category and keyword mix, the work-product
  ledger, commonality clusters, and the session drill-down rows.

  Two different footings, worth keeping straight:

  * **Recurrence is deterministic and label-free.** An exactly repeated task
    is the same user-text hash — the content-addressed `text_sha256` the derivation
    layer already stores — grouped across sessions with zero LLM involvement.
    The task key is the boundary message's first *non-reminder* user text block,
    the same reminder rule the digest applies (`Digest.reminder_text?/1`),
    so a harness injection never becomes a "repeated task". Where content
    was not retained the reminder check cannot run and the first text block
    stands — the metadata-tier approximation, documented rather than hidden.
  * **Everything else reads labels**, and only *attached* ones: an insight
    row whose `turn_id` was nilified by reingest and not yet re-anchored is
    stale and must not count in a rollup.

  Clusters use greedy word-set Jaccard similarity over summaries: deterministic
  and simple, and replaced by embeddings where clustering has run. Ordering is pinned everywhere so the same
  plane always reports the same rows.

  ## Placing a request on the ephemeral tier, and where that inference is wrong

  With nothing stored (ADR-0074), `ephemeral_runs/1` has to infer which turn
  each request was *serving*. `LabeledRequest` records the turn a request
  **closed**, and every read that prices or places a request wants the turn it
  was **serving** — the one after. Accretion answers that from stored
  boundaries; without them the sequence itself is the only evidence, and it
  suffices because the closed turn does not move while a turn is open. A
  `tool_result`-only message is not a boundary, so every request of one turn
  records the same label. A change in that label is a turn boundary, a run of
  requests sharing one is a turn, and **run `i` was serving the turn run
  `i+1` closed**. The last run is the session's still-open turn and correctly
  has no label.

  Three ways that goes wrong, in decreasing order of how much it matters:

  * **Two adjacent byte-identical turns merge.** The memo gives them one
    label, so their runs read as one and everything after shifts by a turn.
    Nothing in the data can tell them apart — that is what a content-addressed
    memo means — and it is the one failure that misattributes rather than
    declines.
  * **A dropped label declines rather than misfiles.** A run whose label never
    landed carries `nil`, so its predecessor's serving turn resolves to `nil`
    and lands unplaced. The `dropped` and `missed` series on
    `ixway_extract_ephemeral_turns_total` are how an operator sizes that.
  * **A partial drop inside a run costs nothing**, because a `nil` request
    joins the run in progress rather than splitting it. The exception is a
    `nil` at the head of a run, which joins its predecessor and is misplaced
    by one turn.

  A window that cuts a session mid-way needs no special case: a run's serving
  turn is named by its successor whether or not its predecessor is visible.
  """

  import Ecto.Query

  alias Ixway.Intel
  alias Ixway.Intel.Clustering
  alias Ixway.Org

  alias Ixway.Observe.{Agent, Message, Outputs, RequestRecord, Session, Sessions, ToolCall}

  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    Digest,
    HarnessPrompt,
    LabeledCall,
    LabeledRequest,
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Query.Filter
  alias Ixway.Repo

  alias Ixway.Observe.Extract.Insights.{SessionPath, Spend, Tools, Turns}

  @cluster_threshold 0.5
  @default_limit 20
  @sample_chars 120

  # Recurrence reads a byte prefix of each boundary text block, never the
  # block: enough for the reminder check and the sample, bounded on a plane
  # whose boundary blocks total tens of megabytes. The position cap bounds
  # the scan per boundary message the same way — the first real user text
  # sits within the first handful of blocks, after however many injected
  # markers; a boundary whose head is *all* markers drops out of recurrence
  # rather than keying on one.
  @text_prefix_bytes 1024
  @text_extract_chars 600

  # The quality floor. Two turns that both opened "ok" are not one task done
  # twice, and an exact-match key cannot tell them apart from a real prompt.
  # Below seven characters a text cannot name work ("run it" cannot; "run
  # tests" can, and short repeated commands are habits worth seeing); the
  # confirmations below are the short replies that
  # real traffic produces by the thousand, including a few that clear the
  # length floor. Compared after `normalize_task/1` (case, edge punctuation
  # and whitespace folded), so "Continue." and "continue" are one entry.
  # Module attributes, not config: no insights threshold is configurable today
  # and these numbers are a methodology, not a tuning knob — changing one
  # changes what the page means.
  @min_task_chars 7
  @trivial_replies ~w(ok okay k y yes yep yeah yup sure no n nope done next continue proceed
                      thanks thx ty lgtm)
  @trivial_phrases [
    "go on",
    "go ahead",
    "keep going",
    "carry on",
    "do it",
    "yes please",
    "thank you",
    "looks good",
    "sounds good",
    "ok thanks",
    "ok thank you"
  ]

  # Text blocks the harness (not the person) wrote, beyond the markers the
  # turn digest strips (`Digest.reminder_text?/1`: Claude Code's reminders and
  # local-command records, Codex's environment, instructions and plugin
  # blocks; a change there re-keys only turns carrying the marker). Recurrence
  # applies its own superset so the
  # exact-match key never lands on injected context: IDE selections and
  # open-file notes, hook output, background-task notices, shell passthrough
  # records, interruption and compaction preambles, skill preambles, and
  # Codex's abort wrapper (each seen
  # in `mix ixway.audit`'s harness wrapper inventory or Codex's own format).
  @harness_prefixes [
    "<ide_opened_file>",
    "<ide_selection>",
    "<ide_diagnostics>",
    "<user-prompt-submit-hook>",
    "<session-start-hook>",
    "<command-message>",
    "<command-args>",
    "<task-notification>",
    "<bash-input>",
    "<bash-stdout>",
    "<bash-stderr>",
    "<local-command-stderr>",
    "<turn_aborted>",
    "Caveat: The messages below were generated by the user while running local commands",
    "This session is being continued from a previous conversation",
    "[Request interrupted by user",
    "Base directory for this skill:"
  ]
  # A turn that opens with a slash command carries the command's *expansion*
  # as its next text block — constant across every use of the command, so it
  # would read as a repeated task. The command is the task; those turns are
  # excluded, not keyed.
  @command_marker "<command-name>"

  @recurrence_reasons [:trivial, :harness, :command, :unverifiable]

  @typedoc """
  One repeated-task group: the same opening user text, more than once.

    * `turns` / `repeats` — occurrences, and `turns - 1`: the runs after the
      first, the part a skill or template could have absorbed.
    * `tokens` — billed tokens of every request that served those turns (the
      whole tool loop), over the turns this scope admitted. A count of what
      the repeated turns cost to run, not a price and not a saving.
    * `people` — distinct principals the turns resolve to; turns whose
      identity resolves to nobody count in `unattributed`, never as a person.
    * `reach` — `:shared` (two or more people: a candidate for a shared skill
      or template), `:personal` (one: a personal habit) or `:unknown`.
    * `first_seen` / `last_seen` — when the first request of the earliest and
      latest turn arrived.
    * `harness` — the `HarnessPrompt` kind when a coding tool, not a person,
      wrote the text: real repetition, but not the people's work.
  """
  @type recurrence_group :: %{
          text_sha256: binary(),
          sample: String.t() | nil,
          harness: String.t() | nil,
          turns: pos_integer(),
          repeats: pos_integer(),
          sessions: pos_integer(),
          people: non_neg_integer(),
          unattributed: non_neg_integer(),
          reach: :shared | :personal | :unknown,
          tokens: non_neg_integer(),
          first_seen: DateTime.t() | nil,
          last_seen: DateTime.t() | nil,
          turn_ids: [Ecto.UUID.t()]
        }

  @typedoc """
  The repeated-tasks report: the `groups` shown, the true `total` number of
  repeated groups before the limit, and how many boundary turns were left out
  of recurrence by rule (`excluded`, by reason).
  """
  @type recurrence_report :: %{
          groups: [recurrence_group()],
          total: non_neg_integer(),
          excluded: %{atom() => non_neg_integer()},
          sort: :repeats | :people | :tokens
        }

  @doc """
  Repeated task groups, most-repeated first; see `recurrence_report/1`. Groups
  of one are not recurrence and are not reported.
  """
  @spec recurrence_groups(opts :: keyword()) :: [recurrence_group()]
  def recurrence_groups(opts \\ []), do: recurrence_report(opts).groups

  @doc """
  The repeated-tasks report. A turn's key is the digest of its first real
  user text: the first text block among the boundary's leading blocks that is
  not harness markup. Turns left out by rule are counted in `:excluded`
  rather than keyed on boilerplate — bare confirmations and texts under
  #{@min_task_chars} characters (`:trivial`), boundaries made only of
  injected markup (`:harness`), slash-command turns (`:command`), and turns
  whose text is not retained and so cannot be told from injected context
  (`:unverifiable`).

  Options: `:filter` (scopes the turns, window included), `:limit` (groups
  returned, default #{@default_limit}; `:all` for every group), `:sort`
  (`:repeats` default, `:people`, `:tokens`). `total` is the group count
  before the limit. Tokens are read for every group, over exactly the turns
  the filter admitted.
  """
  @spec recurrence_report(opts :: keyword()) :: recurrence_report()
  def recurrence_report(opts \\ []) do
    limit = Keyword.get(opts, :limit, @default_limit)
    sort = Keyword.get(opts, :sort, :repeats)
    {keyed, excluded} = opts |> boundary_texts() |> keyed_turns()

    repeated =
      keyed
      |> Enum.group_by(& &1.sha)
      |> Enum.filter(fn {_sha, rows} -> length(rows) > 1 end)

    turn_ids = for {_sha, rows} <- repeated, row <- rows, do: row.turn_id
    session_ids = for {_sha, rows} <- repeated, row <- rows, uniq: true, do: row.session_id
    tokens = turn_tokens(turn_ids, session_ids)

    groups =
      repeated
      |> Enum.map(fn {sha, rows} -> recurrence_group(sha, rows, tokens) end)
      |> Enum.sort_by(&recurrence_order(&1, sort))

    %{
      groups: if(limit == :all, do: groups, else: Enum.take(groups, limit)),
      total: length(groups),
      excluded: excluded,
      sort: sort
    }
  end

  @doc "Orders recurrence groups by `:repeats`, `:people` or `:tokens`, descending."
  @spec order_recurrence(groups :: [recurrence_group()], sort :: atom()) :: [recurrence_group()]
  def order_recurrence(groups, sort), do: Enum.sort_by(groups, &recurrence_order(&1, sort))

  defp recurrence_group(sha, rows, tokens) do
    people = rows |> Enum.map(& &1.principal) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    seen = rows |> Enum.map(& &1.at) |> Enum.reject(&is_nil/1)

    %{
      text_sha256: sha,
      sample: Enum.find_value(rows, & &1.sample),
      harness: Enum.find_value(rows, & &1.harness),
      turns: length(rows),
      repeats: length(rows) - 1,
      sessions: rows |> Enum.map(& &1.session_id) |> Enum.uniq() |> length(),
      people: length(people),
      unattributed: Enum.count(rows, &is_nil(&1.principal)),
      reach: reach(length(people)),
      tokens: rows |> Enum.map(&Map.get(tokens, &1.turn_id, 0)) |> Enum.sum(),
      first_seen: Enum.min(seen, DateTime, fn -> nil end),
      last_seen: Enum.max(seen, DateTime, fn -> nil end),
      turn_ids: rows |> Enum.map(& &1.turn_id) |> Enum.sort()
    }
  end

  defp reach(0), do: :unknown
  defp reach(1), do: :personal
  defp reach(_many), do: :shared

  # Every order is descending on its own measure, then the others, then the
  # digest, so the report is reproducible.
  defp recurrence_order(group, :people), do: {-group.people, -group.turns, group.text_sha256}
  defp recurrence_order(group, :tokens), do: {-group.tokens, -group.turns, group.text_sha256}
  defp recurrence_order(group, _repeats), do: {-group.turns, -group.people, group.text_sha256}

  @doc """
  Labeled turns rolled up by activity × domain. `group: :session` adds a
  `:slice` naming the session each row counts within; the default is one
  global mix. Only attached insight rows count — see the moduledoc.
  """
  @spec category_mix(opts :: keyword()) :: [map()]
  def category_mix(opts \\ []), do: opts |> Turns.facts() |> categories(opts)

  @doc "Keywords by how many labeled turns carry them, most common first."
  @spec keyword_mix(opts :: keyword()) :: [%{keyword: String.t(), turns: pos_integer()}]
  def keyword_mix(opts \\ []), do: opts |> Turns.facts() |> keywords(opts)

  @doc """
  `category_mix/1` and `keyword_mix/1` from one read of the labeled-turn
  facts, for a page that shows both: each reads every labeled turn in scope.
  """
  @spec label_mix(opts :: keyword()) :: %{mix: [map()], keywords: [map()]}
  def label_mix(opts \\ []) do
    facts = Turns.facts(opts)
    %{mix: categories(facts, opts), keywords: keywords(facts, opts)}
  end

  defp categories(facts, opts) do
    group = Keyword.get(opts, :group, :none)

    facts
    |> Enum.group_by(fn fact -> {slice(group, fact), fact.activity, fact.domain} end)
    |> Enum.map(fn {{slice, activity, domain}, rows} ->
      row = %{activity: activity, domain: domain, turns: length(rows)}
      if group == :none, do: row, else: Map.put(row, :slice, slice)
    end)
    |> Enum.sort_by(&{-&1.turns, &1.activity, &1.domain})
  end

  defp keywords(facts, opts) do
    facts
    |> Enum.flat_map(& &1.keywords)
    |> Enum.frequencies()
    |> Enum.map(fn {keyword, turns} -> %{keyword: keyword, turns: turns} end)
    |> Enum.sort_by(&{-&1.turns, &1.keyword})
    |> Enum.take(Keyword.get(opts, :limit, @default_limit))
  end

  @typedoc """
  The work-product ledger: counts by kind, one page of the rows behind
  them, how many rows there are in all, how many of those have no turn, and
  how many the page's rows are drawn from.
  """
  @type product_ledger :: %{
          counts: [map()],
          recent: [map()],
          total: non_neg_integer(),
          unanchored: non_neg_integer(),
          matching: non_neg_integer()
        }

  @doc """
  What the spend produced: work-product counts by kind, plus one page of
  the rows, newest first, with enough anchoring to walk to the turn that
  produced each. An unanchored row (nilified by reingest, not yet
  re-attached) still counts toward `total` — its existence is a fact — but
  it has no session to link to, so the ledger lists only anchored rows
  unless `unanchored: true`; `unanchored` says how many are being held back.

  `limit:` and `offset:` page the *query*: the ledger used to stop at the
  twenty newest rows before the page paginated them, so every product past
  the twentieth was unreachable however far a reader paged. `limit: nil`
  reads every row. `kind:` lists one kind (`counts` stays across all kinds,
  so the chips that choose a kind keep showing the others), and `matching`
  is the size of the list that produces. `filter:` is a
  `%Ixway.Query.Filter{}`, scoping the counts and the page alike.
  """
  @spec product_ledger(opts :: keyword()) :: product_ledger()
  def product_ledger(opts \\ []) do
    filter = Keyword.get(opts, :filter)
    show_unanchored? = Keyword.get(opts, :unanchored, false)
    kind = Keyword.get(opts, :kind)

    rows =
      Repo.all(
        from(wp in WorkProduct,
          group_by: [wp.kind, is_nil(wp.turn_id)],
          select: %{kind: wp.kind, unanchored?: is_nil(wp.turn_id), count: count(wp.id)}
        )
        |> product_scope(filter)
      )

    visible = if show_unanchored?, do: rows, else: Enum.reject(rows, & &1.unanchored?)

    counts =
      visible
      |> Enum.group_by(& &1.kind, & &1.count)
      |> Enum.map(fn {kind, counts} -> %{kind: kind, count: Enum.sum(counts)} end)
      |> Enum.sort_by(&{-&1.count, &1.kind})

    recent =
      Repo.all(
        from(wp in WorkProduct,
          left_join: m in Message,
          on: m.id == wp.turn_id,
          left_join: a in Agent,
          on: a.id == m.agent_id,
          order_by: [asc: is_nil(wp.turn_id), desc: wp.inserted_at, asc: wp.id],
          limit: ^Keyword.get(opts, :limit, @default_limit),
          offset: ^Keyword.get(opts, :offset, 0),
          select: %{
            id: type(wp.id, Ecto.UUID),
            kind: wp.kind,
            title: wp.title,
            # The labeler's prose about the product. It was stored but
            # never rendered — the ledger showed a title and dropped the
            # sentence explaining it.
            detail: wp.detail,
            source: wp.source,
            refs: wp.refs,
            turn_id: type(wp.turn_id, Ecto.UUID),
            tool_call_id: type(wp.tool_call_id, Ecto.UUID),
            output_id: type(wp.output_id, Ecto.UUID),
            session_id: type(a.session_id, Ecto.UUID),
            inserted_at: wp.inserted_at
          }
        )
        |> product_scope(filter)
        |> product_visibility(show_unanchored?, kind)
      )
      |> attach_outputs()

    # The counts already sum to the ledger's size; a second count query
    # would only be a second place for the two to disagree.
    %{
      counts: counts,
      recent: recent,
      total: rows |> Enum.map(& &1.count) |> Enum.sum(),
      unanchored: rows |> Enum.filter(& &1.unanchored?) |> Enum.map(& &1.count) |> Enum.sum(),
      matching:
        counts
        |> Enum.filter(&(is_nil(kind) or &1.kind == kind))
        |> Enum.map(& &1.count)
        |> Enum.sum()
    }
  end

  defp product_visibility(query, show_unanchored?, kind) do
    query
    |> then(&if show_unanchored?, do: &1, else: where(&1, [wp], not is_nil(wp.turn_id)))
    |> then(&if kind, do: where(&1, [wp], wp.kind == ^kind), else: &1)
  end

  # A product is in scope through the turn that produced it. An unanchored
  # product (nilified by reingest) has no turn to be admitted through, so it
  # drops out of a ledger narrowed by any clause — except under a window
  # alone, where its own `inserted_at` stands in for when its turn opened.
  defp product_scope(query, filter) do
    cond do
      unscoped?(filter) ->
        query

      Filter.clauses(filter) == [] ->
        {from, to} = Filter.time_bounds(filter)
        unanchored = dynamic([wp], is_nil(wp.turn_id))

        unanchored =
          if from, do: dynamic([wp], ^unanchored and wp.inserted_at >= ^from), else: unanchored

        unanchored =
          if to, do: dynamic([wp], ^unanchored and wp.inserted_at < ^to), else: unanchored

        turns = turn_scope(filter)
        where(query, ^dynamic([wp], wp.turn_id in subquery(turns) or ^unanchored))

      true ->
        where(query, [wp], wp.turn_id in subquery(turn_scope(filter)))
    end
  end

  # The durable output (ADR-0067) behind a product: the one the labeler
  # linked (`work_products.output_id`) first, else the one its
  # producing tool call minted — the join history labeled before the link
  # still answers through. Aggregates (`code_change` over several paths)
  # carry neither and get `nil`; the row then renders as it always did.
  defp attach_outputs(products) do
    linked = products |> Enum.map(& &1.output_id) |> Enum.reject(&is_nil/1) |> Outputs.by_id()

    by_call =
      products
      |> Enum.filter(&is_nil(&1.output_id))
      |> Enum.map(& &1.tool_call_id)
      |> Enum.reject(&is_nil/1)
      |> Outputs.by_tool_call()

    Enum.map(products, fn product ->
      output = Map.get(linked, product.output_id) || Map.get(by_call, product.tool_call_id)
      Map.put(product, :output, output)
    end)
  end

  @doc """
  All-time actual spend beside the ledger: the "$X" of "$X → N commits".
  `cost_usd` is nil when nothing priced — UNPRICED is never $0.
  """
  @spec spend_summary(opts :: keyword()) :: %{
          cost_usd: Decimal.t() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer()
        }
  def spend_summary(opts \\ []) do
    Repo.one(
      from(r in RequestRecord,
        as: :request,
        select: %{
          cost_usd: sum(r.cost_usd),
          requests: count(r.id),
          unpriced: filter(count(r.id), r.unpriced)
        }
      )
      |> Turns.scope(opts)
    )
  end

  @typedoc "One commonality cluster: summaries sharing most of their words."
  @type cluster :: %{summary: String.t(), turns: pos_integer(), turn_ids: [Ecto.UUID.t()]}

  @doc """
  Commonality clusters. Embedding-based when embedding clustering has run
  for the current generation (`Ixway.Intel.Clustering.view/2` — semantic
  neighbourhoods, the thing the Jaccard below could never see); otherwise
  the deterministic word-set Jaccard fold this function shipped with,
  which remains the answer on deployments without a configured embedder.
  Same shape either way, so the page needs no opinion.
  """
  @spec clusters(opts :: keyword()) :: [cluster()]
  def clusters(opts \\ []) do
    generation = Keyword.get(opts, :generation, Intel.generation())

    case Clustering.view(generation, opts) do
      [] -> jaccard_clusters(opts)
      embedding_clusters -> narrow_clusters(embedding_clusters, Keyword.get(opts, :filter))
    end
  end

  # An embedding cluster keeps its identity under a filter — its index is
  # its address — and loses the members the scope excludes; one with no
  # member left is not shown.
  defp narrow_clusters(clusters, filter) do
    if unscoped?(filter) do
      clusters
    else
      admitted = MapSet.new(Repo.all(turn_scope(filter)))

      clusters
      |> Enum.map(fn cluster ->
        members = Enum.filter(cluster.turn_ids, &MapSet.member?(admitted, &1))
        %{cluster | turn_ids: members, turns: length(members)}
      end)
      |> Enum.reject(&(&1.turns == 0))
    end
  end

  # Greedy word-set Jaccard over turn summaries: each summary joins the
  # first cluster whose leader it overlaps ≥ #{@cluster_threshold} with, in
  # pinned turn order, so the fold is reproducible run to run.
  defp jaccard_clusters(opts) do
    limit = Keyword.get(opts, :limit, @default_limit)

    {clusters, _index, _next} =
      opts
      |> Keyword.take([:filter])
      |> Turns.facts()
      |> Enum.sort_by(& &1.turn_id)
      |> Enum.reduce({%{}, %{}, 0}, &assign_cluster/2)

    clusters
    # Back to creation order before the final sort, so ties still break the
    # way the fold met them.
    |> Enum.sort_by(fn {id, _cluster} -> id end)
    |> Enum.map(fn {_id, cluster} ->
      %{
        summary: cluster.summary,
        turns: length(cluster.members),
        turn_ids: Enum.sort(cluster.members)
      }
    end)
    |> Enum.sort_by(&{-&1.turns, &1.summary})
    |> Enum.take(limit)
  end

  @typedoc """
  One session's drill-down rows: turn chips in thread order, plus three
  lookup maps for annotating what the page already draws — call intents by
  `tool_call_id` (the tool-call table), by hex block hash (the flame graph's
  block frames), and the turn each request served, by request id (the
  timeline's bars) — see `by_request/2`.
  """
  @type session_insights :: %{
          turns: [map()],
          calls: %{Ecto.UUID.t() => String.t()},
          call_blocks: %{String.t() => String.t()},
          by_request: %{Ecto.UUID.t() => served_turn()}
        }

  @typedoc "The turn a request served: its id, and its summary where labeled."
  @type served_turn :: %{turn_id: Ecto.UUID.t(), summary: String.t() | nil}

  @doc """
  The drill-down rows for one session — chips, and the hover annotations.

  The flame graph and timeline draw structure the observation plane already
  computed; these maps let their tooltips say what each piece *was for*
  without the graph layers learning anything about insights: a frame or bar
  looks itself up by the reference it already carries.
  """
  @spec for_session(session_id :: Ecto.UUID.t()) :: session_insights()
  def for_session(session_id) do
    turns =
      [session_id: session_id]
      |> Turns.facts()
      |> Enum.sort_by(& &1.seq)
      |> Enum.map(
        &Map.take(&1, [:turn_id, :summary, :activity, :domain, :keywords, :work_context, :topics])
      )

    call_rows =
      Repo.all(
        from lc in LabeledCall,
          join: ci in CallInsight,
          on: ci.id == lc.call_insight_id,
          join: t in ToolCall,
          on: t.id == lc.tool_call_id,
          where: type(t.session_id, Ecto.UUID) == ^session_id,
          select: %{
            tool_call_id: type(lc.tool_call_id, Ecto.UUID),
            use_hash: t.use_block_hash,
            result_hash: t.result_block_hash,
            summary: ci.summary
          }
      )

    call_blocks =
      for row <- call_rows,
          hash <- [row.use_hash, row.result_hash],
          not is_nil(hash),
          into: %{},
          do: {Base.encode16(hash, case: :lower), row.summary}

    %{
      turns: turns,
      calls: Map.new(call_rows, &{&1.tool_call_id, &1.summary}),
      call_blocks: call_blocks,
      by_request: by_request(session_id, turns)
    }
  end

  @doc """
  The turn each request was serving, by request id.

  A request serves the highest-`seq` boundary message it carried. `DISTINCT
  ON` keeps this one row per request server-side — a request replays its
  whole history, so the client-side version would ship requests × turns rows
  to keep one each.

  Only requests serving one of `turns` (maps carrying `turn_id` and
  `summary`) are returned; each entry is a `served_turn/0`. The turn id is
  returned alongside the summary so a surface can find the turn's row
  (`turn_spans/2` is the inverse map) rather than only quote its label —
  dropping the id was the earlier mistake this corrects.
  """
  @spec by_request(session_id :: Ecto.UUID.t(), turns :: [map()]) ::
          %{Ecto.UUID.t() => served_turn()}
  def by_request(_session_id, []), do: %{}

  def by_request(session_id, turns) do
    summaries = Map.new(turns, &{&1.turn_id, &1.summary})

    Repo.all(
      from r in RequestRecord,
        join: m in Message,
        on: m.id == r.serving_turn_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        where: type(a.session_id, Ecto.UUID) == ^session_id,
        select: {type(r.id, Ecto.UUID), type(r.serving_turn_id, Ecto.UUID)}
    )
    |> Enum.flat_map(fn {request_id, turn_id} ->
      case Map.fetch(summaries, turn_id) do
        {:ok, summary} -> [{request_id, %{turn_id: turn_id, summary: summary}}]
        :error -> []
      end
    end)
    |> Map.new()
  end

  @typedoc "Plane-wide counts that size every other number on the page."
  @type org_coverage :: %{
          sessions: non_neg_integer(),
          summarized_sessions: non_neg_integer(),
          turns: non_neg_integer(),
          labeled_turns: non_neg_integer(),
          models: [String.t()],
          taxonomies: [String.t()]
        }

  @doc """
  The denominators. `sessions` counts **conversational** sessions only.

  A plane that labels through the `self` backend opens one session per
  labeling call, so `sessions` as a bare row count is dominated by the
  labeler talking to itself — 3,354 of 3,798 rows on an early deployment.
  A session whose every request is excluded-class is not a conversation, and
  a headline count that says otherwise is off by more than an order of
  magnitude. One definition, here, reusing `Eligibility`'s class list rather
  than a second copy of it.

  `opts[:filter]` scopes every denominator the same way `purpose_spend/1`
  is scoped — a unit's coverage line reads "labels on N% of *this unit's*
  turns" — and every numerator with it.

  `labeled_turns` is a subset of `turns` by construction, so the ratio
  cannot pass 100%. A stored turn counts once, labeled or not, whichever
  tier labeled it: an ephemeral label pinned to it (ADR-0278) is the same
  turn, not a second one. A label the ephemeral tier anchored on a request
  with no stored turn (`Turns.unstored_labeled_turns/1`) is a turn the plane knows
  of only because it was labeled, so it joins both sides.
  """
  @spec org_coverage(opts :: keyword()) :: org_coverage()
  def org_coverage(opts \\ []) do
    sessions = Repo.aggregate(subquery(Turns.conversational_sessions_query(opts)), :count)
    {stored_turns, labeled_stored_turns} = Turns.stored_turn_coverage(opts)
    unstored = Turns.unstored_labeled_turns(opts)

    provenance =
      Repo.all(
        from ti in TurnInsight,
          distinct: true,
          select: {ti.model_id, ti.taxonomy_version}
      )

    %{
      sessions: sessions,
      # Session-summary coverage, stated for the same reason turn coverage is:
      # every archetype number below is a count over the summarized half, and
      # a reader cannot size one without knowing how big that half is. It also
      # happens to be the only place a labeling run's progress is visible.
      summarized_sessions:
        Repo.one(
          from ls in LabeledSession,
            join: c in subquery(Turns.conversational_sessions_query(opts)),
            on: c.session_id == ls.session_id,
            select: count(ls.id)
        ),
      turns: stored_turns + unstored,
      labeled_turns: labeled_stored_turns + unstored,
      models: provenance |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort(),
      taxonomies: provenance |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
    }
  end

  # -- the session label -----------------------------------------------------

  @typedoc """
  One session's summary, or why it has none. The `state` is the whole point:
  a page must distinguish a session still running from one waiting on a
  labeling pass from one the tier is switched off for.
  """
  @type session_summary ::
          %{
            state: :labeled,
            insight: SessionInsight.t(),
            settled_at: DateTime.t(),
            stale?: boolean()
          }
          | %{state: :live | :pending | :off | :no_labeled_turns}

  @doc """
  The session-level summary for one session (ADR-0034), or a named reason it
  has none.

  Four different absences, four different literals — the honesty rule this
  layer inherits. "In progress" is not "pending a run", which is not "the
  tier is off", which is not "no turn here is labeled". A page that renders
  all four as an empty panel has told the reader nothing.
  """
  @spec session_summary(session :: Session.t()) :: session_summary()
  def session_summary(%Session{} = session) do
    case anchored_insight(session.id) do
      {%SessionInsight{} = insight, anchored_at} ->
        %{
          state: :labeled,
          insight: insight,
          settled_at: Sessions.settled_at(session),
          stale?: overtaken?(session, anchored_at)
        }

      nil ->
        %{state: unlabeled_session_state(session)}
    end
  end

  # Whether the session took content after this label was anchored *to it*
  # (ADR-0041) — never against the insight row's creation time, since a memo
  # hit attaches a label minted for another session weeks earlier.
  #
  # A timestamp rather than a digest rebuild, so it over-reports: `last_seen_at`
  # moves on requests that add no labeled turn. That is the correct direction —
  # a false "behind" costs a pass, a false "current" is a reader trusting a
  # summary that omits half the conversation.
  defp overtaken?(%Session{last_seen_at: %DateTime{} = seen}, %DateTime{} = anchored_at),
    do: DateTime.compare(seen, anchored_at) == :gt

  defp overtaken?(_session, _anchored_at), do: false

  defp unlabeled_session_state(session) do
    cond do
      not Sessions.settled?(session) -> :live
      not Extract.session_tier?() -> :off
      session_has_labeled_turn?(session.id) -> :pending
      true -> :no_labeled_turns
    end
  end

  # Selects the anchor's own instant alongside the label — one more column on
  # a join already being made, and the only honest basis for staleness.
  defp anchored_insight(session_id) do
    Repo.one(
      from ls in LabeledSession,
        join: si in SessionInsight,
        on: si.id == ls.session_insight_id,
        where: type(ls.session_id, Ecto.UUID) == ^session_id,
        select: {si, ls.inserted_at}
    )
  end

  # Both anchor grains, or a no-capture session reads `no_labeled_turns` while
  # its path is showing labeled turns — the two would be describing the same
  # session and disagreeing (ADR-0074).
  defp session_has_labeled_turn?(session_id) do
    Repo.exists?(
      from lt in LabeledTurn,
        join: m in Message,
        on: m.id == lt.turn_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        where: type(a.session_id, Ecto.UUID) == ^session_id
    ) or
      Repo.exists?(
        from lr in LabeledRequest,
          join: r in RequestRecord,
          on: r.id == lr.gateway_request_id,
          where: type(r.derived_session_id, Ecto.UUID) == ^session_id
      )
  end

  defp slice(:none, _fact), do: nil
  defp slice(:session, fact), do: fact.session_id

  # -- recurrence plumbing ---------------------------------------------------

  # Each boundary message's leading text blocks, in position order, with the
  # identity of the request that opened the turn (who) and when it arrived.
  # `keyed_turns/1` decides which block, if any, keys each turn.
  defp boundary_texts(opts) do
    Turns.boundary_text_query(@text_prefix_bytes)
    |> boundary_scope(Keyword.get(opts, :filter))
    |> Repo.all()
    |> boundary_turns()
  end

  @doc """
  Each given turn's opening text, keyed exactly as repeated tasks key it
  (`keyed_turns/1`: harness markup skipped, slash commands, bare
  confirmations and unretained text left out), as `%{turn_id => %{sha:,
  text:, harness:}}`. `text` is a bounded prefix, enough to key a template;
  `harness` names the `HarnessPrompt` kind when a coding tool wrote the
  request. Turns left out by rule are absent.
  """
  @spec opening_texts(turn_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => %{sha: binary(), text: String.t() | nil, harness: String.t() | nil}
        }
  def opening_texts(turn_ids) do
    turn_ids
    |> Enum.chunk_every(5_000)
    |> Enum.flat_map(fn chunk ->
      {keyed, _excluded} =
        Turns.boundary_text_query(@text_prefix_bytes)
        |> where([m], m.id in ^chunk)
        |> Repo.all()
        |> boundary_turns()
        |> keyed_turns()

      keyed
    end)
    |> Map.new(&{&1.turn_id, Map.take(&1, [:sha, :text, :harness])})
  end

  defp boundary_turns(rows) do
    mapping = if rows == [], do: nil, else: Org.global_mapping()

    rows
    |> Enum.map(&Map.put(&1, :text, block_text(&1)))
    |> Enum.group_by(& &1.turn_id)
    |> Enum.map(fn {_turn_id, blocks} -> {blocks, principal(hd(blocks).identity, mapping)} end)
  end

  defp principal(identity, mapping) do
    case Org.resolve(identity, mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  # One key per turn, or the reason the turn is left out of recurrence.
  defp keyed_turns(turns) do
    Enum.reduce(turns, {[], Map.new(@recurrence_reasons, &{&1, 0})}, &key_turn/2)
  end

  defp key_turn({blocks, principal}, {keyed, excluded}) do
    case task_key(blocks) do
      {:ok, row} -> {[Map.put(row, :principal, principal) | keyed], excluded}
      {:excluded, reason} -> {keyed, Map.update!(excluded, reason, &(&1 + 1))}
    end
  end

  # The first block that is the person's words. Harness markup is skipped to
  # the next block; a block whose text is not retained cannot be classified,
  # so the turn is excluded rather than keyed on what may be injected.
  defp task_key([]), do: {:excluded, :harness}
  defp task_key([%{text: nil} | _rest]), do: {:excluded, :unverifiable}

  defp task_key([%{text: text} = block | rest]) do
    cond do
      command_text?(text) ->
        {:excluded, :command}

      harness_text?(text) ->
        task_key(rest)

      trivial_text?(text) ->
        {:excluded, :trivial}

      true ->
        {:ok, block |> Map.put(:sample, sample(block)) |> Map.put(:harness, harness_kind(block))}
    end
  end

  defp command_text?(text), do: String.starts_with?(String.trim_leading(text), @command_marker)

  defp harness_text?(text) do
    trimmed = String.trim_leading(text)

    Digest.reminder_text?(trimmed) or
      Enum.any?(@harness_prefixes, &String.starts_with?(trimmed, &1))
  end

  @doc "The shortest opening text that can name a repeated task."
  @spec min_task_chars() :: pos_integer()
  def min_task_chars, do: @min_task_chars

  @doc false
  # Public for its unit tests: whether an opening text is too slight to be a
  # task — under the character floor, or a bare confirmation.
  @spec trivial_text?(text :: String.t()) :: boolean()
  def trivial_text?(text) do
    normalized = normalize_task(text)

    String.length(normalized) < @min_task_chars or normalized in @trivial_replies or
      normalized in @trivial_phrases
  end

  defp normalize_task(text) do
    text
    |> String.downcase()
    |> String.replace(~r/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/u, "")
    |> String.replace(~r/\s+/u, " ")
  end

  defp boundary_scope(query, filter) do
    if unscoped?(filter),
      do: query,
      else: where(query, [m], m.id in subquery(turn_scope(filter)))
  end

  # The opening text is a prefix; the recognizers only read its head.
  defp harness_kind(%{text: text}), do: HarnessPrompt.kind(text)

  defp sample(%{text: nil}), do: nil
  defp sample(%{text: text}), do: text |> String.slice(0, @sample_chars) |> String.trim()

  # The text behind a fetched block prefix. A block that fit inside the
  # prefix decodes exactly; a bigger one is truncated JSON, and the lenient
  # path recovers the text value's own beginning — all this layer needs for
  # the reminder check and the sample.
  defp block_text(%{prefix: nil}), do: nil

  defp block_text(%{prefix: prefix, byte_len: byte_len}) when byte_len <= @text_prefix_bytes do
    case Jason.decode(prefix) do
      {:ok, %{"text" => text}} -> text
      _undecodable -> nil
    end
  end

  defp block_text(%{prefix: prefix}), do: extract_text_prefix(prefix)

  @doc false
  # Public for its unit tests only: recovers the beginning of a truncated
  # canonical text block's `"text"` value without a full JSON parse —
  # Postgres cannot extract it server-side (real traffic contains NUL
  # escapes jsonb refuses), and shipping whole blocks to read a prefix moves
  # tens of megabytes. Finds the first `"text":"` key (canonical JSON is
  # key-sorted, so it leads for the shapes traffic has) and unescapes until
  # the value closes, the output cap is reached, or the truncation point
  # cuts an escape short.
  @spec extract_text_prefix(prefix :: binary()) :: String.t() | nil
  def extract_text_prefix(prefix) do
    case :binary.match(prefix, ~s("text":")) do
      :nomatch ->
        nil

      {start, length} ->
        prefix
        |> binary_part(start + length, byte_size(prefix) - start - length)
        |> unescape([], 0)
    end
  end

  @simple_escapes %{
    ?" => ?",
    ?\\ => ?\\,
    ?/ => ?/,
    ?n => ?\n,
    ?t => ?\t,
    ?r => ?\r,
    ?b => ?\b,
    ?f => ?\f
  }

  defp unescape(_rest, acc, chars) when chars >= @text_extract_chars, do: finish_text(acc)
  defp unescape(<<>>, acc, _chars), do: finish_text(acc)
  defp unescape(<<?", _rest::binary>>, acc, _chars), do: finish_text(acc)

  defp unescape(<<?\\, ?u, hex::binary-size(4), rest::binary>>, acc, chars),
    do: unescape_unicode(hex, rest, acc, chars)

  defp unescape(<<?\\, escaped, rest::binary>>, acc, chars)
       when is_map_key(@simple_escapes, escaped),
       do: unescape(rest, [Map.fetch!(@simple_escapes, escaped) | acc], chars + 1)

  # A truncated or unknown escape: everything before it is still text.
  defp unescape(<<?\\, _rest::binary>>, acc, _chars), do: finish_text(acc)

  defp unescape(<<byte, rest::binary>>, acc, chars), do: unescape(rest, [byte | acc], chars + 1)

  defp unescape_unicode(hex, rest, acc, chars) do
    case Integer.parse(hex, 16) do
      {high, ""} when high in 0xD800..0xDBFF ->
        unescape_surrogate(high, rest, acc, chars)

      # A lone low surrogate is as unusable as NUL; both end the prefix.
      {code, ""} when code > 0 and code not in 0xDC00..0xDFFF ->
        unescape(rest, [<<code::utf8>> | acc], chars + 1)

      _unusable ->
        finish_text(acc)
    end
  end

  defp unescape_surrogate(high, <<?\\, ?u, low_hex::binary-size(4), rest::binary>>, acc, chars) do
    case Integer.parse(low_hex, 16) do
      {low, ""} when low in 0xDC00..0xDFFF ->
        pair = 0x10000 + (high - 0xD800) * 0x400 + (low - 0xDC00)
        unescape(rest, [<<pair::utf8>> | acc], chars + 1)

      _not_low ->
        finish_text(acc)
    end
  end

  defp unescape_surrogate(_high, _truncated, acc, _chars), do: finish_text(acc)

  # The prefix cut can land mid-codepoint; keep the longest valid head so
  # `String` functions downstream never see invalid bytes.
  defp finish_text(acc) do
    text = acc |> Enum.reverse() |> IO.iodata_to_binary()
    valid_head(text, byte_size(text))
  end

  defp valid_head(_text, 0), do: ""

  defp valid_head(text, size) do
    head = binary_part(text, 0, size)
    if String.valid?(head), do: head, else: valid_head(text, size - 1)
  end

  # Billed tokens per turn: the requests *serving* each turn (the request's
  # highest-seq boundary names it, the `by_request/2` rule), summed over
  # their own billed input and output. Deliberately not an attribution join:
  # a repeated turn's blocks are content-addressed and shared plane-wide, so
  # summing attribution rows through the turns' blocks multi-counts every
  # shared hash — an early deployment reported one 269-turn group at
  # 79.8M "attributed" tokens that way. What a reader means by "what did the
  # repeats cost" is what was billed while executing them, and that lives on
  # the request rows, scoped here to the sessions the groups touch.
  defp turn_tokens(turn_ids, session_ids) do
    turn_ids
    |> Turns.turn_billing(session_ids)
    |> Map.new(fn {turn_id, billed} -> {turn_id, billed.tokens} end)
  end

  # -- clustering ------------------------------------------------------------

  # Clusters are keyed by creation order (`next`) and carried beside a word
  # index, `word => [cluster id]`. A leader's word set never changes once it
  # exists — joining a cluster only appends a member — so the index is
  # append-only and always describes the leaders exactly.
  defp assign_cluster(fact, {clusters, index, next}) do
    words = word_set(fact.summary)

    case first_match(words, index, clusters) do
      nil ->
        cluster = %{summary: fact.summary, words: words, members: [fact.turn_id]}
        {Map.put(clusters, next, cluster), index_words(index, words, next), next + 1}

      id ->
        clusters =
          Map.update!(clusters, id, &%{&1 | members: [fact.turn_id | &1.members]})

        {clusters, index, next}
    end
  end

  # The first leader, in creation order, that the summary belongs with.
  #
  # Testing every leader is quadratic in labeled turns. The bound that avoids
  # it: for `|A∩B| / |A∪B| >= t`, substituting `|B| >= |A∩B|` gives
  # `|A∩B| >= t·|A|`, so a leader worth testing already shares at least `t` of
  # the *incoming* summary's own words. The index names exactly those and the
  # survivors still face the real Jaccard, so the prune changes which leaders
  # are asked, never the answer.
  #
  # A summary with no words matches nothing and falls out as an empty
  # candidate list.
  defp first_match(words, index, clusters) do
    needed = ceil(@cluster_threshold * MapSet.size(words))

    words
    |> Enum.flat_map(&Map.get(index, &1, []))
    |> Enum.frequencies()
    |> Enum.filter(fn {_id, shared} -> shared >= needed end)
    |> Enum.map(fn {id, _shared} -> id end)
    |> Enum.sort()
    |> Enum.find(&(jaccard(words, Map.fetch!(clusters, &1).words) >= @cluster_threshold))
  end

  defp index_words(index, words, id) do
    Enum.reduce(words, index, &Map.update(&2, &1, [id], fn ids -> [id | ids] end))
  end

  defp word_set(summary) do
    summary
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> MapSet.new()
  end

  defp jaccard(a, b) do
    union = MapSet.union(a, b) |> MapSet.size()

    if union == 0 do
      0.0
    else
      MapSet.intersection(a, b) |> MapSet.size() |> Kernel./(union)
    end
  end

  @type purpose_spend :: Spend.purpose_spend()

  @type archetype_slice :: Spend.archetype_slice()

  @type product_kind_spend :: Spend.product_kind_spend()

  @type served_products :: Spend.served_products()

  @doc "Groups spend by served activity, keeping overhead, unplaced traffic and unpriced requests visible."
  @spec purpose_spend(opts :: keyword()) :: [purpose_spend()]
  defdelegate purpose_spend(opts \\ []), to: Spend

  @doc "Builds a classifier for placing individual requests in the same buckets as purpose_spend/1."
  @spec purpose_placer(opts :: keyword()) ::
          (%{id: Ecto.UUID.t(), request_class: String.t() | nil} ->
             {String.t(), String.t() | nil})
  defdelegate purpose_placer(opts \\ []), to: Spend

  @doc "Builds the SQL expression for the activity a request served."
  @spec purpose_expression(opts :: keyword()) :: Ecto.Query.dynamic_expr()
  defdelegate purpose_expression(opts \\ []), to: Spend

  @doc "Groups conversational session spend by archetype and outcome, including unsummarized sessions."
  @spec archetype_spend(opts :: keyword()) :: [archetype_slice()]
  defdelegate archetype_spend(opts \\ []), to: Spend

  @doc "The bucket name for a session without a summary."
  @spec unsummarized_label() :: String.t()
  defdelegate unsummarized_label(), to: Spend

  @doc "Reports billed requests for turns producing each kind of work product."
  @spec product_kind_spend(opts :: keyword()) ::
          %{
            kinds: [product_kind_spend()],
            distinct_cost_usd: Decimal.t() | nil,
            distinct_requests: non_neg_integer(),
            distinct_priced_requests: non_neg_integer(),
            distinct_unpriced: non_neg_integer()
          }
  defdelegate product_kind_spend(opts \\ []), to: Spend

  @doc "Groups serving-request costs and pricing coverage by turn."
  @spec turn_costs(opts :: keyword()) :: %{
          Ecto.UUID.t() => %{
            cost: Decimal.t() | nil,
            tokens: non_neg_integer(),
            requests: non_neg_integer(),
            priced_requests: non_neg_integer(),
            unpriced: non_neg_integer()
          }
        }
  defdelegate turn_costs(opts \\ []), to: Spend

  @doc "Returns the served turn and its work products for each supplied request."
  @spec served_products(request_ids :: [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => served_products()
        }
  defdelegate served_products(request_ids), to: Spend

  @doc "The distinct bucket names for excluded traffic and conversational traffic with no serving turn."
  @spec residual_labels() :: %{overhead: String.t(), unplaced: String.t()}
  defdelegate residual_labels(), to: Spend

  @type path_turn :: SessionPath.path_turn()

  @type turn_span :: SessionPath.turn_span()

  @type phase :: SessionPath.phase()

  @doc "Reconstructs the session timeline including missing labels, coverage and work products."
  @spec session_path(session_id :: Ecto.UUID.t()) :: %{
          turns: [path_turn()],
          coverage: map(),
          provenance: map(),
          products: [map()]
        }
  defdelegate session_path(session_id), to: SessionPath

  @doc "Finds the opening turn of each agent in the session."
  @spec first_turn_by_agent(session_id :: Ecto.UUID.t()) :: %{Ecto.UUID.t() => Ecto.UUID.t()}
  defdelegate first_turn_by_agent(session_id), to: SessionPath

  @doc "Returns request timing and billing spans for the session’s turns."
  @spec turn_spans(session_id :: Ecto.UUID.t(), turn_ids :: [Ecto.UUID.t()]) ::
          %{Ecto.UUID.t() => turn_span()}
  defdelegate turn_spans(session_id, turn_ids), to: SessionPath

  @doc "Groups consecutive turns by activity and domain."
  @spec phases(turns :: [path_turn()]) :: [phase()]
  defdelegate phases(turns), to: SessionPath

  @doc "Whether a turn is a subagent check-in to display beside the main path."
  @spec check_in?(turn :: map()) :: boolean()
  defdelegate check_in?(turn), to: SessionPath

  @doc "Folds consecutive repeated work without losing the underlying turns."
  @spec fold_repeats(turns :: [map()]) :: [map()]
  defdelegate fold_repeats(turns), to: SessionPath

  @type call_intent :: Tools.call_intent()

  @type activity_slice :: Tools.activity_slice()

  @doc "Returns labeled calls for a tool, with intent, placement and cost."
  @spec tool_call_intents(tool_name :: String.t(), opts :: keyword()) :: [call_intent()]
  defdelegate tool_call_intents(tool_name, opts \\ []), to: Tools

  @doc "Groups the tool’s attributed tokens by activity, retaining unlabeled use."
  @spec tool_activity_split(tool_name :: String.t(), scope :: keyword()) :: [activity_slice()]
  defdelegate tool_activity_split(tool_name, scope \\ []), to: Tools

  @type turn_row :: Turns.turn_row()

  @doc "Whether a reader has neither a filter clause nor a time bound."
  @spec unscoped?(filter :: Filter.t() | nil) :: boolean()
  defdelegate unscoped?(filter), to: Turns

  @doc "Lists recent labeled turns, with billing summed over the requests each turn served."
  @spec turns(filter :: Filter.t(), opts :: [limit: pos_integer()]) :: [turn_row()]
  defdelegate turns(filter, opts \\ []), to: Turns

  @doc "Counts all boundary turns and the labeled subset under the same filters."
  @spec turn_coverage(filter :: Filter.t()) :: %{
          turns: non_neg_integer(),
          labeled: non_neg_integer()
        }
  defdelegate turn_coverage(filter), to: Turns

  @doc "Builds a keyword predicate against the named insight binding."
  @spec keyword_clause(binding :: atom(), field :: :keyword, op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  defdelegate keyword_clause(binding, field, op, value), to: Turns

  @doc "Selects turns with matching work products."
  @spec turn_product_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  defdelegate turn_product_scope(op, value), to: Turns

  @doc "Selects turns with a matching tool use."
  @spec turn_tool_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  defdelegate turn_tool_scope(op, value), to: Turns

  @doc "Selects turns by prompt cluster."
  @spec turn_cluster_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  defdelegate turn_cluster_scope(op, value), to: Turns

  @doc "Selects turns by the opening text of a recurring task."
  @spec turn_recurrence_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  defdelegate turn_recurrence_scope(op, value), to: Turns

  @doc "Applies the session and request filters to labeled turn IDs."
  @spec turn_scope(filter :: Filter.t()) :: Ecto.Query.t()
  defdelegate turn_scope(filter), to: Turns

  @doc "Matches tool uses correlated to a turn boundary."
  @spec boundary_tool_scope(op :: atom(), value :: term()) :: Ecto.Query.t()
  defdelegate boundary_tool_scope(op, value), to: Turns

  @doc "Finds requests in sessions with a matching archetype or outcome."
  @spec request_session_scope(column :: :archetype | :outcome, op :: atom(), value :: term()) ::
          Ecto.Query.t()
  defdelegate request_session_scope(column, op, value), to: Turns

  @doc "Selects requests by the label, product or tool of the turn they served."
  @spec served_turn_scope(
          field :: :activity | :domain | :keyword | :tool | :kind,
          op :: atom(),
          value :: term()
        ) :: Ecto.Query.t()
  defdelegate served_turn_scope(field, op, value), to: Turns
end
