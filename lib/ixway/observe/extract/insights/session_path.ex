defmodule Ixway.Observe.Extract.Insights.SessionPath do
  @moduledoc "Builds a session’s chronological path, agent entry points and folded activity phases."

  import Ecto.Query

  alias Ixway.Observe.{Agent, Message, RequestRecord, ToolCall}

  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    Eligibility,
    LabeledCall,
    LabeledRequest,
    LabeledTurn,
    TurnInsight,
    WorkProduct
  }

  alias Ixway.Repo

  alias Ixway.Observe.Extract.Insights.Turns

  # -- the session path ------------------------------------------------------

  # The one reason `coverage/1` must tell apart from the others, so it is
  # compared by value rather than matched as prose.
  @ineligible_reason "not labeled — only background requests carried this turn, and those " <>
                       "are never labeled"

  @typedoc """
  One turn on the session path. Labeled or not — an unlabeled turn is a row
  with a stated reason, never an omission — plus what the turn cost, how long
  it ran, and how many requests it took, which is the shape of the work the
  label alone cannot say.
  """
  @type path_turn :: %{
          turn_id: Ecto.UUID.t(),
          agent_id: Ecto.UUID.t(),
          agent_kind: String.t() | nil,
          agent_key: String.t() | nil,
          parent_agent_key: String.t() | nil,
          labeled?: boolean(),
          provisional?: boolean(),
          reason: String.t() | nil,
          summary: String.t() | nil,
          activity: String.t() | nil,
          domain: String.t() | nil,
          keywords: [String.t()],
          started_at: DateTime.t() | nil,
          ended_at: DateTime.t() | nil,
          requests: non_neg_integer() | nil,
          request_ids: [Ecto.UUID.t()] | nil,
          billed_tokens: non_neg_integer() | nil,
          calls: [map()],
          products: [map()]
        }

  @doc """
  One session's path: every boundary turn in **wall-clock** order, with the
  label where one exists, the work it produced, and the shape of the work
  around it.

  Wall clock, not `seq`. `seq` is the message index *within an agent's
  thread*, so a session with subagents interleaves main-agent turn 5 with
  subagent turn 5 and ties break on whatever the sort met first — the
  "ordered list of turns" was not ordered. Requests place a turn in real
  time, and that is the only ordering a reader can reason about.

  `requests` is loop depth, and it is the number this view exists to surface:
  a turn served by one request was an exchange, a turn served by thirty-one
  was a long agentic loop, and nothing else in the product says which.

  `billed_tokens` is what the serving requests were billed — deliberately not
  a sum over the turn's attribution rows. Blocks are content-addressed and
  shared plane-wide, so summing through them multi-counts every shared hash
  (`turn_tokens/2` records the 79.8M-token version of that mistake).

  `request_ids` names the serving requests (`nil` where `requests` is), so a
  surface that already holds the session's requests — the timeline's bars —
  can group them by turn without a second read.

  Read on demand by the session timeline only, and re-read there only on a
  derivation event. It is several joins per session — `turn_spans/2` is the
  expensive one — and has no business on the 400ms refresh path the graphs
  share or on the one-second in-flight tick.
  """
  @spec session_path(session_id :: Ecto.UUID.t()) :: %{
          turns: [path_turn()],
          coverage: map(),
          provenance: map(),
          products: [map()]
        }
  def session_path(session_id) do
    rows = path_rows(session_id)
    turn_ids = Enum.map(rows, & &1.turn_id)

    spans = turn_spans(session_id, turn_ids)
    calls = calls_by_turn(session_id)
    products = products_by_turn(session_id)

    turns =
      rows
      |> Enum.map(fn row ->
        # `nil`, not zero. A turn no request carried a boundary for was not
        # measured — 38% of turns on one deployment, where a single
        # request replays a whole reconstructed thread — and rendering that
        # as "0 req" would read as "did no work" rather than "not known".
        # An ephemeral row brings its own span: its turn has no id to look one
        # up by, and the run that served it is where the measurement is.
        span =
          Map.get(row, :span) ||
            Map.get(spans, row.turn_id, %{requests: nil, request_ids: nil, billed_tokens: nil})

        row
        |> Map.delete(:span)
        |> Map.merge(%{
          started_at: Map.get(span, :started_at),
          ended_at: Map.get(span, :ended_at),
          requests: span.requests,
          request_ids: span.request_ids,
          billed_tokens: span.billed_tokens,
          calls: Map.get(calls, row.turn_id, []),
          products: Map.get(row, :products) || Map.get(products, row.turn_id, [])
        })
      end)
      # By wall clock — as an integer. `Enum.sort_by/2` on a tuple holding a
      # `DateTime` falls back to Erlang term order, which compares struct
      # fields alphabetically: `day` before `month` before `year`. It sorts,
      # it just does not sort by time. A turn no request served has no place
      # on a clock, so it sorts last rather than at an invented instant.
      |> Enum.sort_by(&{started_key(&1.started_at), &1.seq, &1.turn_id})

    %{
      turns: turns,
      coverage: coverage(turns),
      provenance: provenance(session_id),
      products: Enum.flat_map(turns, & &1.products)
    }
  end

  @doc """
  Each agent of a session mapped to its earliest boundary turn.

  The way *into* a subagent's work from the call that spawned it: an agent
  has no page of its own (ADR-0064's entities-without-a-page), so the
  address of "what this subagent did" is the first turn of its own lane on
  the merged timeline. An agent that carried no boundary turn is absent
  rather than mapped to nothing.
  """
  @spec first_turn_by_agent(session_id :: Ecto.UUID.t()) :: %{Ecto.UUID.t() => Ecto.UUID.t()}
  def first_turn_by_agent(session_id) do
    Repo.all(
      from m in Message,
        join: a in Agent,
        on: a.id == m.agent_id,
        where: m.turn_boundary and type(a.session_id, Ecto.UUID) == ^session_id,
        distinct: m.agent_id,
        order_by: [asc: m.agent_id, asc: m.seq],
        select: {type(m.agent_id, Ecto.UUID), type(m.id, Ecto.UUID)}
    )
    |> Map.new()
  end

  # Every boundary turn of the session, labeled or not. The left join is the
  # point: `facts/1` inner-joins and can only describe the labeled half.
  #
  # A session with no boundary messages at all is a no-capture session
  # (ADR-0074) — nothing accreted, so there is nothing to left-join to — and
  # its turns come from the ephemeral runs instead. `if`, not a union: a
  # session is one shape or the other, since the requests that would accrete
  # are exactly the requests that would anchor.
  defp path_rows(session_id) do
    case stored_path_rows(session_id) do
      [] ->
        ephemeral_path_rows(session_id)

      rows ->
        auxiliary =
          ephemeral_path_rows(session_id)
          |> Enum.filter(&(&1.agent_kind in ["utility", "compaction"]))

        rows ++ auxiliary
    end
  end

  # Ordered turn rows for a session whose content was never stored.
  #
  # `turn_id` is nil, and so is `agent_kind` — a no-capture deployment writes
  # no `messages`, so which agent held a turn is not knowable and rendering
  # "main" would be a guess. The span *is* knowable: a turn's requests are the
  # run that served it, and their timestamps and billed tokens are ledger
  # facts, not inference. What is inferred is only which turn that run served
  # (see `Turns.ephemeral_runs/1`).
  defp ephemeral_path_rows(session_id) do
    products = ephemeral_products_by_session(session_id)

    [session_id: session_id]
    |> Turns.ephemeral_runs()
    |> Enum.flat_map(&Turns.serving_runs/1)
    |> Enum.reject(fn {run, _label} ->
      Map.get(run, :auxiliary?, false) and not is_nil(hd(run.rows).serving_turn_id)
    end)
    |> Enum.with_index(fn {run, label}, index ->
      %{
        turn_id: nil,
        seq: index,
        agent_kind: if(Map.get(run, :auxiliary?, false), do: hd(run.rows).request_class),
        # Present and nil, like every other unknowable field here: readers ask a
        # turn for its agent, and an absent key raised where nil reads "none".
        agent_id: nil,
        agent_key: nil,
        parent_agent_key: nil,
        labeled?: true,
        provisional?: false,
        summary: label.summary,
        activity: label.activity,
        domain: label.domain,
        work_context: label.work_context,
        keywords: label.keywords || [],
        reason: nil,
        span: span_of(run),
        products: Map.get(products, label.insight_id, [])
      }
    end)
  end

  # A work product's `turn_id` is nil under this tier, so `products_by_turn/1`
  # reaches none of them. They are not lost — `WorkProduct` carries
  # `turn_insight_id` and an ephemeral turn row *is* its insight, so the label
  # is the join.
  #
  # Without this, `SessionInsight`'s changeset (ADR-0034) gates `delivered` on
  # evidence it cannot read, and every no-capture session degrades to
  # `partial` even where a detector proved a commit or a test run.
  #
  # Named for the tier rather than `products_by_insight/1`, which the turns
  # index already uses for a function taking insight ids rather than a session.
  defp ephemeral_products_by_session(session_id) do
    Repo.all(
      from wp in WorkProduct,
        join: lr in LabeledRequest,
        on: lr.turn_insight_id == wp.turn_insight_id,
        join: r in RequestRecord,
        on: r.id == lr.gateway_request_id,
        where: type(r.derived_session_id, Ecto.UUID) == ^session_id,
        distinct: wp.id,
        order_by: [asc: wp.id, asc: wp.kind],
        select: %{
          insight_id: type(wp.turn_insight_id, Ecto.UUID),
          turn_id: nil,
          kind: wp.kind,
          title: wp.title,
          source: wp.source,
          refs: wp.refs
        }
    )
    |> Enum.group_by(& &1.insight_id)
  end

  defp span_of(%{rows: rows}) do
    %{
      requests: length(rows),
      # The stored-span path publishes these (`session_path/1`'s `turn_row`),
      # and the ephemeral run knows them just as well — it *is* the requests.
      # Omitting the key rather than the value would make every reader of a
      # path row branch on which tier produced it.
      request_ids: Enum.map(rows, & &1.request_id),
      billed_tokens: rows |> Enum.map(& &1.billed) |> Enum.sum(),
      started_at: extreme(rows, & &1.requested_at, &Enum.min/3),
      ended_at: extreme(rows, &(&1.completed_at || &1.requested_at), &Enum.max/3)
    }
  end

  defp stored_path_rows(session_id) do
    excluded = Eligibility.excluded_classes()
    labeling = if Extract.configured_backend() == :off, do: :off, else: :on

    Repo.all(
      from m in Message,
        join: a in Agent,
        on: a.id == m.agent_id,
        left_join: lt in LabeledTurn,
        on: lt.turn_id == m.id,
        left_join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        where: m.turn_boundary and type(a.session_id, Ecto.UUID) == ^session_id,
        select: %{
          turn_id: type(m.id, Ecto.UUID),
          seq: m.seq,
          agent_id: type(a.id, Ecto.UUID),
          agent_kind: a.kind,
          agent_key: a.agent_key,
          # What the client said spawned this lane (ADR-0113). The row already
          # carries the spawn *call* when one was recognized; this is the other
          # provenance, and the difference matters to a reader — an asserted
          # edge is exact where a matched one is inference.
          parent_agent_key: a.parent_agent_key,
          labeled?: not is_nil(ti.id),
          provisional?: coalesce(lt.provisional, false),
          work_context: ti.work_context,
          summary: ti.summary,
          activity: ti.activity,
          domain: ti.domain,
          keywords: ti.keywords,
          content_missing?:
            fragment(
              """
              EXISTS (
                SELECT 1 FROM messages tm
                JOIN message_blocks mb ON mb.message_id = tm.id
                JOIN content_blocks cb ON cb.hash = mb.block_hash
                WHERE tm.turn_id = ? AND cb.content IS NULL
                  AND cb.block_type NOT IN ('thinking', 'redacted_thinking')
              )
              """,
              m.id
            ),
          eligible?:
            fragment(
              """
              EXISTS (
                SELECT 1 FROM gateway_requests r
                WHERE r.id = ? AND NOT (r.request_class = ANY(?))
              )
              """,
              m.first_request_id,
              ^excluded
            )
        }
    )
    |> Enum.map(fn row ->
      row
      |> Map.put(:keywords, row.keywords || [])
      |> Map.put(:reason, unlabeled_reason(row, labeling))
      |> Map.delete(:eligible?)
      |> Map.delete(:content_missing?)
    end)
  end

  # Absence is stated, never implied, and in the reader's words: the reason
  # renders on the session page as the row's text. Three causes a read can
  # tell apart — a turn labeling is never allowed to describe, a turn it
  # would describe but is switched off for, and one it has not reached yet.
  # No command in any of them: the page beside the row carries the step.
  defp unlabeled_reason(%{labeled?: true}, _labeling), do: nil
  defp unlabeled_reason(%{eligible?: false}, _labeling), do: @ineligible_reason
  defp unlabeled_reason(_eligible, :off), do: "not labeled — labeling is off"

  defp unlabeled_reason(%{content_missing?: true}, :on),
    do:
      "not labeled — in-memory labeling has not produced a label; " <>
        "content is unavailable for backfill"

  defp unlabeled_reason(_eligible, :on),
    do: "not labeled yet — each turn is labeled shortly after it goes quiet"

  @typedoc """
  What served one turn: the requests (loop depth, and their ids in
  `requested_at` order), what they were billed, and the wall-clock span from
  the earliest dispatch to the latest completion (`nil` where none completed).
  """
  @type turn_span :: %{
          requests: pos_integer(),
          request_ids: [Ecto.UUID.t()],
          billed_tokens: non_neg_integer(),
          started_at: DateTime.t(),
          ended_at: DateTime.t() | nil
        }

  @doc """
  Turn → the requests that served it, and what they were billed.

  Same rule as `by_request/2`: a request serves the highest-`seq` boundary it
  carried, so every request appears under at most one turn. Only turns some
  request served have an entry — the caller states the rest as unmeasured,
  never as zero. The ids are what lets a surface holding the session's
  requests already (the timeline's bars) fold them under their turn with no
  second read; the turn-level drill reuses the same map.

  The one expensive read on the session page (measured ~180ms on a
  1,454-turn session), and tagged `telemetry_options: [session_path: true]`
  so a test can prove which events re-run it.
  """
  @spec turn_spans(session_id :: Ecto.UUID.t(), turn_ids :: [Ecto.UUID.t()]) ::
          %{Ecto.UUID.t() => turn_span()}
  def turn_spans(_session_id, []), do: %{}

  def turn_spans(session_id, _turn_ids) do
    serving =
      Repo.all(
        from(r in RequestRecord,
          join: m in Message,
          on: m.id == r.serving_turn_id,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: type(a.session_id, Ecto.UUID) == ^session_id,
          select: %{
            turn_id: type(r.serving_turn_id, Ecto.UUID),
            request_id: type(r.id, Ecto.UUID),
            requested_at: r.requested_at,
            completed_at: r.completed_at,
            billed:
              coalesce(r.total_input_tokens, 0) +
                coalesce(fragment("(? ->> 'output_tokens')::bigint", r.usage), 0)
          }
        ),
        telemetry_options: [session_path: true]
      )

    serving
    |> Enum.group_by(& &1.turn_id)
    |> Map.new(fn {turn_id, rows} ->
      rows = Enum.sort_by(rows, &{DateTime.to_unix(&1.requested_at, :microsecond), &1.request_id})

      {turn_id,
       %{
         requests: length(rows),
         request_ids: Enum.map(rows, & &1.request_id),
         billed_tokens: rows |> Enum.map(& &1.billed) |> Enum.sum(),
         # `DateTime` as the sorter, never the default: term order on the
         # struct compares `day` before `year`.
         started_at: extreme(rows, & &1.requested_at, &Enum.min/3),
         ended_at: extreme(rows, & &1.completed_at, &Enum.max/3)
       }}
    end)
  end

  defp extreme(rows, field, pick) do
    rows
    |> Enum.map(field)
    |> Enum.reject(&is_nil/1)
    |> pick.(DateTime, fn -> nil end)
  end

  defp started_key(nil), do: :infinity
  defp started_key(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  # Tool calls by the turn that issued them — `use_message_id` is the link the
  # tool-call table never followed.
  defp calls_by_turn(session_id) do
    Repo.all(
      from t in ToolCall,
        join: m in Message,
        on: m.id == t.use_message_id,
        left_join: lc in LabeledCall,
        on: lc.tool_call_id == t.id,
        left_join: ci in CallInsight,
        on: ci.id == lc.call_insight_id,
        where: type(t.session_id, Ecto.UUID) == ^session_id and not is_nil(m.turn_id),
        order_by: [asc: m.seq, asc: t.tool_use_id],
        select: %{
          id: type(t.id, Ecto.UUID),
          turn_id: type(m.turn_id, Ecto.UUID),
          tool_name: t.tool_name,
          is_error: t.is_error,
          resolved: not is_nil(t.result_message_id),
          summary: ci.summary
        }
    )
    |> Enum.group_by(& &1.turn_id)
  end

  defp products_by_turn(session_id) do
    (Repo.all(
       from wp in WorkProduct,
         join: m in Message,
         on: m.id == wp.turn_id,
         join: a in Agent,
         on: a.id == m.agent_id,
         where: type(a.session_id, Ecto.UUID) == ^session_id,
         order_by: [asc: wp.kind, asc: wp.id],
         select: %{
           turn_id: type(wp.turn_id, Ecto.UUID),
           kind: wp.kind,
           title: wp.title,
           source: wp.source,
           refs: wp.refs
         }
     ) ++ pinned_ephemeral_products(session_id))
    |> Enum.group_by(& &1.turn_id)
  end

  # An in-memory label writes its products with no turn. Once the label is
  # pinned to a stored turn (ADR-0278), the pin is the join.
  defp pinned_ephemeral_products(session_id) do
    Repo.all(
      from wp in WorkProduct,
        join: lt in LabeledTurn,
        on: lt.turn_insight_id == wp.turn_insight_id,
        join: m in Message,
        on: m.id == lt.turn_id,
        join: a in Agent,
        on: a.id == m.agent_id,
        where: is_nil(wp.turn_id) and type(a.session_id, Ecto.UUID) == ^session_id,
        order_by: [asc: wp.kind, asc: wp.id],
        select: %{
          turn_id: type(lt.turn_id, Ecto.UUID),
          kind: wp.kind,
          title: wp.title,
          source: wp.source,
          refs: wp.refs
        }
    )
  end

  # What a reader needs to size every number below it. Stated even at zero:
  # the page must distinguish "nothing labeled" from "nothing to label".
  defp coverage(turns) do
    {labeled, unlabeled} = Enum.split_with(turns, & &1.labeled?)
    {eligible, ineligible} = Enum.split_with(unlabeled, &(&1.reason != @ineligible_reason))

    %{
      turns: length(turns),
      labeled: length(labeled),
      pending: length(eligible),
      ineligible: length(ineligible),
      # How many turns a request actually placed in time. Below this, the
      # per-turn request and token figures are absent rather than zero.
      measured: Enum.count(turns, & &1.requests)
    }
  end

  # The unit of measurement behind this session's labels. More than one model
  # or taxonomy version means the rows are not one measurement, and the page
  # says so rather than presenting the mix as if it were.
  defp provenance(session_id) do
    rows =
      Repo.all(
        from lt in LabeledTurn,
          join: ti in TurnInsight,
          on: ti.id == lt.turn_insight_id,
          join: m in Message,
          on: m.id == lt.turn_id,
          join: a in Agent,
          on: a.id == m.agent_id,
          where: type(a.session_id, Ecto.UUID) == ^session_id,
          distinct: true,
          select: %{model_id: ti.model_id, taxonomy_version: ti.taxonomy_version}
      )

    %{
      models: rows |> Enum.map(& &1.model_id) |> Enum.uniq() |> Enum.sort(),
      taxonomies: rows |> Enum.map(& &1.taxonomy_version) |> Enum.uniq() |> Enum.sort()
    }
  end

  @typedoc "A run of consecutive turns sharing an activity × domain."
  @type phase :: %{
          activity: String.t() | nil,
          domain: String.t() | nil,
          labeled?: boolean(),
          turns: [path_turn()],
          billed_tokens: non_neg_integer(),
          requests: non_neg_integer(),
          measured: non_neg_integer(),
          returned?: boolean()
        }

  @doc """
  Run-length encode the path into phases: consecutive turns sharing an
  activity × domain.

  A phase whose activity appeared earlier and was left is marked `returned?`
  — the session came back to it, which is the deterministic half of "where
  did this double back" and needs no label beyond the two axes.

  **Unlabeled turns never bridge a phase.** A run of them is its own segment,
  because joining the labeled turns on either side of a gap would fabricate
  continuity across exactly the turns nothing is known about.
  """
  @spec phases(turns :: [path_turn()]) :: [phase()]
  def phases(turns) do
    turns
    |> Enum.chunk_by(&{&1.labeled?, &1.activity, &1.domain})
    |> Enum.map_reduce(MapSet.new(), fn [first | _rest] = chunk, seen ->
      key = {first.activity, first.domain}

      phase = %{
        activity: first.activity,
        domain: first.domain,
        labeled?: first.labeled?,
        turns: chunk,
        # Phases sum what was measured and say nothing about the rest.
        billed_tokens: chunk |> Enum.map(&(&1.billed_tokens || 0)) |> Enum.sum(),
        requests: chunk |> Enum.map(&(&1.requests || 0)) |> Enum.sum(),
        measured: Enum.count(chunk, & &1.requests),
        returned?: first.labeled? and MapSet.member?(seen, key)
      }

      {phase, if(first.labeled?, do: MapSet.put(seen, key), else: seen)}
    end)
    |> elem(0)
  end

  @check_in_activities ~w(converse communicate)

  @doc """
  Whether a turn is a subagent's check-in: it talked and did nothing else.

  The labeler sees every exchange a harness has with a running subagent,
  including its own "describe what you just did" probes, and labels each one
  faithfully. On one fifteen-agent session on one deployment, 158 of 262
  turns were these, with summaries like "The agent was asked to describe its
  recent action" thirty-six times over, and they buried the turns that did
  the work.

  Structural rather than textual: a subagent turn whose activity is
  `converse` or `communicate`, that issued no tool call and produced nothing.
  A main-agent turn is never a check-in, because there the conversation *is*
  the user's. An unlabeled turn is not one either, because nothing is known
  about it.
  """
  @spec check_in?(turn :: map()) :: boolean()
  def check_in?(%{provisional?: true}), do: false

  def check_in?(%{agent_kind: "subagent", activity: activity, calls: [], products: []})
      when activity in @check_in_activities,
      do: true

  def check_in?(_turn), do: false

  @doc """
  Fold consecutive turns of one agent that carry the same label into one row.

  The row is the first turn with `repeats` set to how many it stands for,
  `turn_ids` naming all of them (so a deep link to any of them still finds
  its row), and the measurements summed: requests and billed tokens add, and
  calls, products and request ids concatenate. A measurement no member had
  stays `nil` rather than becoming zero. Every other turn gets `repeats: 1`
  and its own id, so a reader handles one shape.

  Only labeled turns fold. Two unlabeled turns share a `nil` summary, which
  says nothing about whether they did the same thing.
  """
  @spec fold_repeats(turns :: [map()]) :: [map()]
  def fold_repeats(turns) do
    turns
    |> Enum.chunk_while(
      nil,
      fn
        turn, nil ->
          {:cont, [turn]}

        turn, [last | _] = run ->
          if repeat?(last, turn), do: {:cont, [turn | run]}, else: {:cont, run, [turn]}
      end,
      fn
        nil -> {:cont, nil}
        run -> {:cont, run, nil}
      end
    )
    |> Enum.map(&fold_run(Enum.reverse(&1)))
  end

  defp repeat?(%{summary: summary, agent_id: agent} = a, %{summary: summary, agent_id: agent} = b)
       when is_binary(summary),
       do:
         a.labeled? and b.labeled? and
           Map.get(a, :provisional?, false) == Map.get(b, :provisional?, false)

  defp repeat?(_a, _b), do: false

  defp fold_run([only]), do: Map.merge(only, %{repeats: 1, turn_ids: [only.turn_id]})

  defp fold_run([first | _rest] = run) do
    last = List.last(run)

    Map.merge(first, %{
      repeats: length(run),
      turn_ids: Enum.map(run, & &1.turn_id),
      ended_at: last.ended_at,
      requests: sum_measured(run, :requests),
      billed_tokens: sum_measured(run, :billed_tokens),
      request_ids: concat_measured(run, :request_ids),
      calls: Enum.flat_map(run, & &1.calls),
      products: Enum.flat_map(run, & &1.products)
    })
  end

  defp sum_measured(run, key) do
    case run |> Enum.map(&Map.get(&1, key)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      values -> Enum.sum(values)
    end
  end

  defp concat_measured(run, key) do
    case run |> Enum.map(&Map.get(&1, key)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      lists -> Enum.concat(lists)
    end
  end
end
