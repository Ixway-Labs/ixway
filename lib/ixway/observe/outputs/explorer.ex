defmodule Ixway.Observe.Outputs.Explorer do
  @moduledoc """
  Reads for `/outputs` and `/outputs/:id` (ADR-0067 slice 2): the
  filtered list with its denominators, one output with everything the
  detail page shows, and the two spend figures an output is allowed to
  carry.

  ## The list is the `:outputs` bindings

  `list/2` and `coverage/1` apply an `Ixway.Query.Filter` through
  `Ixway.Query.Bindings.get(:outputs)`: the output's own columns, the time
  on its `observed_at`, and key, person and unit on the request that
  opened the producing turn — left-joined, as the bindings say, so an
  output whose turn a re-derive nilified is still listed unfiltered.

  ## Spend is two labelled numbers

  `costs/1` answers with the **turn cost** — what the requests serving the
  producing turn were billed, by `Ixway.Observe.Extract.Insights`' rule
  (a request's highest-`seq` boundary names the turn it served) — and the
  **session cost through this turn**: every request of the session that
  had arrived by the time the producing request completed. Neither is a
  partition of session spend across outputs and no ratio is offered; a
  session that made three commits did not spend a third on each.

  ## Related outputs are a heuristic, and say so

  Nothing records which commits a pull request carries — `git` does, and
  no credential is configured to ask it. So "commits in this pull request"
  are the session's commits on the same branch (or, branchless, the same
  repository) observed before the PR opened, and "files in this commit"
  are the files written in the producing turn. Both are labelled as read
  from the session, never as the repository's answer.

  ## Resolution

  `resolution` is `nil` on every row until a credentialed resolver runs
  (ADR-0067's last layer, unbuilt). `resolution_clause/4` binds the
  `resolution` filter — `unresolved` is the nil state — and `resolution/1`
  renders the literal the detail page shows instead of a blank.
  """

  import Ecto.Query

  alias Ixway.Observe.Extract.{LabeledTurn, TurnInsight, WorkProduct}
  alias Ixway.Observe.{Message, Output, OutputAttribution, Outputs}
  alias Ixway.Observe.{RequestRecord, Session, ToolCall}
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @limit 500
  @unresolved "not resolved — no credential configured"

  @typedoc "One output as the explorer lists it."
  @type row :: %{
          id: Ecto.UUID.t(),
          kind: String.t(),
          locator_kind: String.t(),
          locator: String.t(),
          repository: String.t() | nil,
          branch: String.t() | nil,
          title: String.t() | nil,
          confidence: String.t(),
          provenance: String.t(),
          resolution: map() | nil,
          session_id: Ecto.UUID.t(),
          asserted_key: String.t() | nil,
          turn_id: Ecto.UUID.t() | nil,
          tool_call_id: Ecto.UUID.t() | nil,
          key_name: String.t() | nil,
          observed_at: DateTime.t() | nil,
          href: String.t() | nil
        }

  @doc "The list's cap, stated in the page heading."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "The outputs under the filter, newest first, capped at `limit/0`."
  @spec list(filter :: Filter.t(), opts :: [limit: pos_integer()]) :: [row()]
  def list(%Filter{} = filter, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @limit) |> min(@limit)

    base()
    |> Filter.Ecto.apply(filter, Bindings.get(:outputs))
    |> order_by([output: o], desc: o.observed_at, desc: o.inserted_at)
    |> limit(^limit)
    |> select([output: o, session: s, key: k], %{
      id: type(o.id, Ecto.UUID),
      kind: o.kind,
      locator_kind: o.locator_kind,
      locator: o.locator,
      repository: o.repository,
      branch: o.branch,
      title: o.title,
      confidence: o.confidence,
      provenance: o.provenance,
      resolution: o.resolution,
      session_id: type(o.session_id, Ecto.UUID),
      asserted_key: s.asserted_key,
      turn_id: type(o.turn_id, Ecto.UUID),
      tool_call_id: type(o.tool_call_id, Ecto.UUID),
      key_name: k.name,
      observed_at: o.observed_at
    })
    |> Repo.all()
    |> Outputs.with_hrefs()
  end

  @typedoc "The denominators the heading states."
  @type coverage :: %{
          outputs: non_neg_integer(),
          sessions: non_neg_integer(),
          repositories: non_neg_integer(),
          by_kind: [%{kind: String.t(), count: non_neg_integer()}]
        }

  @doc "How many outputs the filter names, across how many sessions and repositories, by kind."
  @spec coverage(filter :: Filter.t()) :: coverage()
  def coverage(%Filter{} = filter) do
    scoped = Filter.Ecto.apply(base(), filter, Bindings.get(:outputs))

    totals =
      scoped
      |> select([output: o], %{
        outputs: count(o.id),
        sessions: count(o.session_id, :distinct),
        repositories: count(o.repository, :distinct)
      })
      |> Repo.one()

    by_kind =
      scoped
      |> group_by([output: o], o.kind)
      |> order_by([output: o], desc: count(o.id), asc: o.kind)
      |> select([output: o], %{kind: o.kind, count: count(o.id)})
      |> Repo.all()

    Map.put(totals, :by_kind, by_kind)
  end

  @typedoc "One bucket of the trend: the period's first day, a kind, and how many outputs."
  @type trend_row :: %{period: Date.t(), kind: String.t(), count: non_neg_integer()}

  @doc """
  Outputs per period by kind, over the same filter as `list/2` and `coverage/1`.

  One grouped count over the scoped rows (an outputs row carries its own
  `observed_at`), so the cost is that of `coverage/1`'s kind count. `bucket`
  is `:day` or `:week` (a week starts on Monday). Outputs with no
  `observed_at` have no period and are left out; the heading's count still
  includes them.
  """
  @spec trend(filter :: Filter.t(), bucket :: :day | :week) :: [trend_row()]
  def trend(%Filter{} = filter, bucket \\ :week) when bucket in [:day, :week] do
    period = period(bucket)

    base()
    |> Filter.Ecto.apply(filter, Bindings.get(:outputs))
    |> where([output: o], not is_nil(o.observed_at))
    |> group_by(^[period, dynamic([output: o], o.kind)])
    |> order_by(^[asc: period])
    |> select(
      ^%{
        period: period,
        kind: dynamic([output: o], o.kind),
        count: dynamic([output: o], count(o.id))
      }
    )
    |> Repo.all()
  end

  @doc """
  What the filter's outputs cost to produce, as a denominator: how many
  distinct turns produced any of them, and what the requests serving those
  turns were billed (the same turn-cost rule `costs/1` uses). Counts and one
  sum, never a ratio. `cost_usd` is `nil` when no producing turn has a
  priced request, and `unpriced` counts the requests whose money is unknown.
  """
  @spec producing(filter :: Filter.t()) :: %{
          turns: non_neg_integer(),
          cost_usd: Decimal.t() | nil,
          unpriced: non_neg_integer()
        }
  def producing(%Filter{} = filter) do
    turns =
      base()
      |> Filter.Ecto.apply(filter, Bindings.get(:outputs))
      |> where([output: o], not is_nil(o.turn_id))
      |> select([output: o], o.turn_id)
      |> distinct(true)

    count = Repo.one(from t in subquery(turns), select: count(t.turn_id))

    spend =
      Repo.one(
        from r in RequestRecord,
          where: r.serving_turn_id in subquery(turns),
          select: %{
            cost_usd: sum(r.cost_usd),
            unpriced: filter(count(r.id), r.unpriced)
          }
      )

    %{turns: count, cost_usd: spend.cost_usd, unpriced: spend.unpriced}
  end

  @typedoc "One repository: its outputs by kind. `repository: nil` is the unresolved remainder."
  @type repository_row :: %{
          repository: String.t() | nil,
          total: non_neg_integer(),
          kinds: [%{kind: String.t(), count: non_neg_integer()}]
        }

  @doc """
  Outputs by repository and kind, largest repository first, unresolved
  last. One grouped count over the scoped rows.
  """
  @spec repositories(filter :: Filter.t()) :: [repository_row()]
  def repositories(%Filter{} = filter) do
    base()
    |> Filter.Ecto.apply(filter, Bindings.get(:outputs))
    |> group_by([output: o], [o.repository, o.kind])
    |> select([output: o], %{repository: o.repository, kind: o.kind, count: count(o.id)})
    |> Repo.all()
    |> Enum.group_by(& &1.repository)
    |> Enum.map(fn {repository, rows} ->
      kinds =
        rows |> Enum.map(&Map.take(&1, [:kind, :count])) |> Enum.sort_by(&{-&1.count, &1.kind})

      %{repository: repository, total: Enum.sum_by(kinds, & &1.count), kinds: kinds}
    end)
    |> Enum.sort_by(&{is_nil(&1.repository), -&1.total, &1.repository})
  end

  @typedoc "How well the filter's outputs are evidenced."
  @type evidence :: %{
          total: non_neg_integer(),
          by_confidence: [%{confidence: String.t(), count: non_neg_integer()}],
          resolved_repository: non_neg_integer(),
          capture_off_keys: non_neg_integer()
        }

  @doc """
  Evidence quality: outputs by confidence (exact, inferred, reported), how
  many carry a resolved repository, and how many active client keys have raw
  capture off (and so mint none).
  """
  @spec evidence(filter :: Filter.t()) :: evidence()
  def evidence(%Filter{} = filter) do
    scoped = Filter.Ecto.apply(base(), filter, Bindings.get(:outputs))

    by_confidence =
      scoped
      |> group_by([output: o], o.confidence)
      |> order_by([output: o], desc: count(o.id), asc: o.confidence)
      |> select([output: o], %{confidence: o.confidence, count: count(o.id)})
      |> Repo.all()

    resolved =
      scoped
      |> where([output: o], not is_nil(o.repository))
      |> select([output: o], count(o.id))
      |> Repo.one()

    off =
      Repo.one(
        from k in Ixway.Gateway.Key,
          where: k.status == "active" and k.raw_capture == false and is_nil(k.role),
          select: count(k.id)
      )

    %{
      total: Enum.sum_by(by_confidence, & &1.count),
      by_confidence: by_confidence,
      resolved_repository: resolved,
      capture_off_keys: off
    }
  end

  @doc """
  The attribution roles (produced, pushed, opened, merged, …) each of the
  given outputs carries, as `%{output_id => [role]}` — one grouped read, so
  a panel of pull requests does not read a timeline apiece.
  """
  @spec roles(output_ids :: [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [String.t()]}
  def roles([]), do: %{}

  def roles(output_ids) do
    Repo.all(
      from at in OutputAttribution,
        where: at.output_id in ^output_ids,
        distinct: true,
        select: {type(at.output_id, Ecto.UUID), at.role}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, roles} -> {id, Enum.sort(roles)} end)
  end

  @doc """
  Pull requests with the commits the session shows under them
  (`by_pull_request/1`), read over only those two kinds so a week of file
  rows cannot crowd them out of the list's cap.
  """
  @spec pull_requests(filter :: Filter.t()) :: [%{pull_request: row() | nil, commits: [row()]}]
  def pull_requests(%Filter{} = filter) do
    filter
    |> Filter.drop(:kind)
    |> Filter.put({:kind, :in, ["pull_request", "commit"]})
    |> list()
    |> by_pull_request()
  end

  # Literal fragments, not a bound unit: Postgres must see the same
  # expression in the select, the group and the order to accept it.
  defp period(:day),
    do: dynamic([output: o], fragment("(date_trunc('day', ?))::date", o.observed_at))

  defp period(:week),
    do: dynamic([output: o], fragment("(date_trunc('week', ?))::date", o.observed_at))

  defp base do
    from(o in Output,
      as: :output,
      join: s in Session,
      as: :session,
      on: s.id == o.session_id,
      left_join: m in Message,
      as: :message,
      on: m.id == o.turn_id,
      left_join: r in RequestRecord,
      as: :request,
      on: r.id == m.first_request_id,
      left_join: k in assoc(r, :virtual_key),
      as: :key
    )
  end

  @doc "The `resolution` filter: `unresolved` is a nil `resolution`, `resolved` anything else."
  @spec resolution_clause(binding :: atom(), field :: atom(), op :: atom(), value :: term()) ::
          Ecto.Query.dynamic_expr()
  def resolution_clause(binding, _field, :eq, value), do: resolved_clause(binding, value)

  def resolution_clause(binding, field, :neq, value),
    do: dynamic(not (^resolution_clause(binding, field, :eq, value)))

  def resolution_clause(binding, field, :in, values) do
    Enum.reduce(values, dynamic(false), fn value, acc ->
      dynamic(^acc or ^resolution_clause(binding, field, :eq, value))
    end)
  end

  def resolution_clause(binding, field, :nin, values),
    do: dynamic(not (^resolution_clause(binding, field, :in, values)))

  # Every output has a resolution state, so `exists` narrows nothing.
  def resolution_clause(_binding, _field, :exists, true), do: dynamic(true)
  def resolution_clause(_binding, _field, _op, _value), do: dynamic(false)

  defp resolved_clause(binding, "resolved"),
    do: dynamic([{^binding, o}], not is_nil(o.resolution))

  defp resolved_clause(binding, "unresolved"), do: dynamic([{^binding, o}], is_nil(o.resolution))
  defp resolved_clause(_binding, _other), do: dynamic(false)

  @doc "The literal the detail page shows for an output nothing has resolved."
  @spec resolution(output :: %{resolution: map() | nil}) :: String.t()
  def resolution(%{resolution: nil}), do: @unresolved

  def resolution(%{resolution: resolution}) when is_map(resolution) do
    Enum.map_join(resolution, " · ", fn {key, value} -> "#{key}: #{value}" end)
  end

  ## One output

  @doc "One output by id with its session and key, or `nil`."
  @spec get(id :: String.t()) :: row() | nil
  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        base()
        |> where([output: o], o.id == ^uuid)
        |> select([output: o, session: s, key: k], %{
          id: type(o.id, Ecto.UUID),
          project_id: type(o.project_id, Ecto.UUID),
          kind: o.kind,
          locator_kind: o.locator_kind,
          locator: o.locator,
          repository: o.repository,
          workspace: o.workspace,
          branch: o.branch,
          title: o.title,
          confidence: o.confidence,
          provenance: o.provenance,
          evidence: o.evidence,
          resolution: o.resolution,
          session_id: type(o.session_id, Ecto.UUID),
          asserted_key: s.asserted_key,
          turn_id: type(o.turn_id, Ecto.UUID),
          tool_call_id: type(o.tool_call_id, Ecto.UUID),
          tool_use_id: o.tool_use_id,
          key_name: k.name,
          observed_at: o.observed_at
        })
        |> Repo.one()
        |> case do
          nil -> nil
          row -> row |> List.wrap() |> Outputs.with_hrefs() |> hd()
        end

      :error ->
        nil
    end
  end

  @typedoc "One step of an output's life: which call did what to it, in which turn."
  @type step :: %{
          role: String.t(),
          turn_id: Ecto.UUID.t() | nil,
          seq: integer() | nil,
          tool_call_id: Ecto.UUID.t() | nil,
          tool_use_id: String.t(),
          tool_name: String.t() | nil,
          at: DateTime.t() | nil
        }

  @doc "The attribution timeline — produced, pushed, opened, merged — in observation order."
  @spec timeline(output_id :: Ecto.UUID.t()) :: [step()]
  def timeline(output_id) do
    Repo.all(
      from at in OutputAttribution,
        left_join: t in ToolCall,
        on: t.id == at.tool_call_id,
        left_join: m in Message,
        on: m.id == at.turn_id,
        left_join: r in RequestRecord,
        on: r.id == m.first_request_id,
        where: at.output_id == ^output_id,
        order_by: [asc: at.inserted_at, asc: at.role],
        select: %{
          role: at.role,
          turn_id: type(at.turn_id, Ecto.UUID),
          seq: m.seq,
          tool_call_id: type(at.tool_call_id, Ecto.UUID),
          tool_use_id: at.tool_use_id,
          tool_name: t.tool_name,
          at: r.requested_at
        }
    )
  end

  @typedoc "What the labeler said the producing turn was."
  @type turn :: %{seq: integer() | nil, summary: String.t() | nil, activity: String.t() | nil}

  @doc "The producing turn's position and label, when it has one."
  @spec turn(turn_id :: Ecto.UUID.t() | nil) :: turn() | nil
  def turn(nil), do: nil

  def turn(turn_id) do
    Repo.one(
      from m in Message,
        left_join: lt in LabeledTurn,
        on: lt.turn_id == m.id,
        left_join: ti in TurnInsight,
        on: ti.id == lt.turn_insight_id,
        where: m.id == ^turn_id,
        select: %{seq: m.seq, summary: ti.summary, activity: ti.activity}
    )
  end

  @doc "The work products the labeler linked to an output — the label's view of it."
  @spec products(output_id :: Ecto.UUID.t()) :: [
          %{id: Ecto.UUID.t(), kind: String.t(), title: String.t() | nil, source: String.t()}
        ]
  def products(output_id) do
    Repo.all(
      from wp in WorkProduct,
        where: wp.output_id == ^output_id,
        order_by: [asc: wp.inserted_at],
        select: %{id: type(wp.id, Ecto.UUID), kind: wp.kind, title: wp.title, source: wp.source}
    )
  end

  @typedoc "One of the two spend figures: a sum, how many requests it covers, how many were unpriced."
  @type figure :: %{
          cost_usd: Decimal.t() | nil,
          requests: non_neg_integer(),
          unpriced: non_neg_integer()
        }

  @doc """
  Turn cost and session cost through this turn, each with its request
  count and its unpriced count — absence is never a $0. "Through this
  turn" ends where the producing turn ends: every request of the session
  that had arrived by the turn's last serving request, so the session
  figure never reads lower than the turn's own. An output whose turn a
  re-derive nilified has no turn figure and a session figure through the
  producing request's completion.
  """
  @spec costs(
          output :: %{
            :session_id => Ecto.UUID.t(),
            :turn_id => Ecto.UUID.t() | nil,
            :observed_at => DateTime.t() | nil,
            optional(atom()) => term()
          }
        ) :: %{turn: figure(), session_through: figure()}
  def costs(output) do
    serving = serving_requests(output)

    through =
      serving |> Enum.map(&elem(&1, 2)) |> Enum.max(DateTime, fn -> output.observed_at end)

    %{
      turn: figure(Enum.map(serving, fn {cost, unpriced, _at} -> {cost, unpriced} end)),
      session_through: session_figure(output.session_id, through)
    }
  end

  # The requests serving the producing turn: a request's highest-`seq`
  # boundary names the turn it served (`Insights.turn_costs/1`'s rule).
  defp serving_requests(%{turn_id: nil}), do: []

  defp serving_requests(%{session_id: session_id, turn_id: turn_id}) do
    Repo.all(
      from r in RequestRecord,
        where: r.derived_session_id == ^session_id and not is_nil(r.serving_turn_id),
        select: {type(r.serving_turn_id, Ecto.UUID), r.cost_usd, r.unpriced, r.requested_at}
    )
    |> Enum.filter(fn {served, _cost, _unpriced, _at} -> served == turn_id end)
    |> Enum.map(fn {_served, cost, unpriced, at} -> {cost, unpriced, at} end)
  end

  defp session_figure(_session_id, nil), do: figure([])

  defp session_figure(session_id, through) do
    Repo.all(
      from r in RequestRecord,
        where: r.derived_session_id == ^session_id and r.requested_at <= ^through,
        select: {r.cost_usd, r.unpriced}
    )
    |> figure()
  end

  defp figure(rows) do
    Enum.reduce(rows, %{cost_usd: nil, requests: 0, unpriced: 0}, fn {cost, unpriced}, acc ->
      %{
        cost_usd: add_cost(acc.cost_usd, cost),
        requests: acc.requests + 1,
        unpriced: acc.unpriced + if(unpriced, do: 1, else: 0)
      }
    end)
  end

  defp add_cost(total, nil), do: total
  defp add_cost(nil, amount), do: amount
  defp add_cost(total, amount), do: Decimal.add(total, amount)

  @typedoc "A labelled group of outputs related to one."
  @type relation :: %{label: String.t(), outputs: [row()]}

  @doc """
  What sits beside an output: a pull request's commits, a commit's files
  and pull request, a file's commits — read from the session, as the
  moduledoc says, never from the repository.
  """
  @spec related(output :: map()) :: [relation()]
  def related(%{kind: "pull_request"} = pr) do
    commits =
      pr.session_id
      |> session_rows()
      |> Enum.filter(&(&1.kind == "commit" and before?(&1, pr) and same_line?(&1, pr)))

    [%{label: "Commits in this pull request, as the session shows them", outputs: commits}]
  end

  def related(%{kind: "commit"} = commit) do
    rows = session_rows(commit.session_id)

    files = Enum.filter(rows, &(&1.kind == "file" and &1.turn_id == commit.turn_id))

    prs =
      Enum.filter(
        rows,
        &(&1.kind == "pull_request" and before?(commit, &1) and same_line?(commit, &1))
      )

    [
      %{label: "Files written in the producing turn", outputs: files},
      %{label: "Pull request opened after it on the same line", outputs: prs}
    ]
  end

  def related(%{kind: "file"} = file) do
    commits =
      file.session_id
      |> session_rows()
      |> Enum.filter(&(&1.kind == "commit" and &1.turn_id == file.turn_id))

    [%{label: "Commits made in the producing turn", outputs: commits}]
  end

  def related(_output), do: []

  defp session_rows(session_id) do
    list(Filter.put(Filter.new(:outputs), {:session, :eq, session_id}))
  end

  defp before?(%{observed_at: a}, %{observed_at: b}) when is_nil(a) or is_nil(b), do: false
  defp before?(%{observed_at: a}, %{observed_at: b}), do: DateTime.compare(a, b) != :gt

  defp same_line?(%{branch: b1, repository: r1}, %{branch: b2, repository: r2}) do
    cond do
      is_binary(b1) and is_binary(b2) -> b1 == b2 and (r1 == r2 or is_nil(r1) or is_nil(r2))
      is_binary(r1) and is_binary(r2) -> r1 == r2
      true -> false
    end
  end

  @doc """
  Groups a listed page by pull request: each pull request with the
  commits `related/1` places under it, then the commits under none —
  pure over the rows already read, so a group is the page, not the plane.
  """
  @spec by_pull_request(rows :: [row()]) :: [%{pull_request: row() | nil, commits: [row()]}]
  def by_pull_request(rows) do
    prs = Enum.filter(rows, &(&1.kind == "pull_request"))
    commits = Enum.filter(rows, &(&1.kind == "commit"))

    {groups, loose} =
      Enum.map_reduce(prs, commits, fn pr, remaining ->
        {mine, rest} =
          Enum.split_with(remaining, fn commit ->
            commit.session_id == pr.session_id and before?(commit, pr) and same_line?(commit, pr)
          end)

        {%{pull_request: pr, commits: mine}, rest}
      end)

    if loose == [], do: groups, else: groups ++ [%{pull_request: nil, commits: loose}]
  end

  @doc "Groups a listed page by repository, unresolved last."
  @spec by_repository(rows :: [row()]) :: [%{repository: String.t() | nil, outputs: [row()]}]
  def by_repository(rows) do
    rows
    |> Enum.group_by(& &1.repository)
    |> Enum.map(fn {repository, outputs} -> %{repository: repository, outputs: outputs} end)
    |> Enum.sort_by(&{is_nil(&1.repository), -length(&1.outputs), &1.repository})
  end
end
