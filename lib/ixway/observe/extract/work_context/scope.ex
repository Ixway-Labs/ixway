defmodule Ixway.Observe.Extract.WorkContext.Scope do
  @moduledoc """
  Dashboard work-context scopes, correlated to the labeled serving turn.

  Values are sorted combinations, identical to the published query columns.
  Correlated predicates never multiply request rows. Negative predicates keep
  unlabeled requests; an absent name/repository/workspace is the Unknown bucket.
  Session-list metrics scope the requests served, so they work before the
  independently opted-in session summary has been written. Outputs use their
  producing turn. Tail rows have no context and wait for the regular reconcile.
  """
  import Ecto.Query
  alias Ixway.Observe.Extract.{LabeledSession, LabeledTurn, SessionInsight, TurnInsight}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{Bindings, Filter}
  alias Ixway.Repo

  @type dimension :: :work_project | :work_repository | :work_workspace

  @keys %{work_project: "name", work_repository: "repository", work_workspace: "workspace"}

  @doc "The label scope correlated to a dashboard's parent and turn column."
  @spec turn_scope(
          parent :: atom(),
          column :: atom(),
          dimension :: dimension(),
          op :: Filter.op(),
          value :: term()
        ) :: Ecto.Query.t()
  def turn_scope(parent, column, dimension, op, value) do
    expression = expression(dimension)
    predicate = predicate(expression, op, value)

    from lt in LabeledTurn,
      join: i in TurnInsight,
      as: :context_insight,
      on: i.id == lt.turn_insight_id,
      where: lt.turn_id == field(parent_as(^parent), ^column),
      where: ^predicate,
      select: 1
  end

  @doc "Work-context-bearing requests correlated to the run inside its project custody."
  @spec trace_scope(dimension :: dimension(), op :: Filter.op(), value :: term()) ::
          Ecto.Query.t()
  def trace_scope(dimension, op, value) do
    predicate = predicate(expression(dimension), op, value)

    from c in Ixway.Execution.Correlation,
      join: r in RequestRecord,
      on: r.id == c.gateway_request_id and r.project_id == c.project_id,
      join: lt in LabeledTurn,
      on: lt.turn_id == r.serving_turn_id,
      join: i in TurnInsight,
      as: :context_insight,
      on: i.id == lt.turn_insight_id,
      where:
        c.project_id == parent_as(:trace).project_id and c.trace_id == parent_as(:trace).trace_id,
      where: ^predicate,
      select: 1
  end

  defp expression(dimension) do
    key = Map.fetch!(@keys, dimension)

    dynamic(
      [context_insight: i],
      fragment("ixway_work_context_values(?, ?)", i.work_context, ^key)
    )
  end

  defp predicate(expr, :eq, value), do: dynamic(^expr == ^value)
  defp predicate(expr, :in, values), do: dynamic(^expr in ^values)
  defp predicate(expr, :exists, true), do: dynamic(not is_nil(^expr))

  defp predicate(expr, op, value) when op in [:contains, :starts_with],
    do: dynamic(ilike(^expr, ^Filter.Ecto.pattern(op, value)))

  @doc "Distinct anchored combinations for selectors; no unanchored memo history."
  @spec options(dimension :: dimension()) :: [String.t()]
  def options(dimension) do
    key = Map.fetch!(@keys, dimension)

    turns =
      from lt in LabeledTurn,
        join: i in TurnInsight,
        on: i.id == lt.turn_insight_id,
        distinct: true,
        select: fragment("ixway_work_context_values(?, ?)", i.work_context, ^key)

    sessions =
      from ls in LabeledSession,
        join: i in SessionInsight,
        on: i.id == ls.session_insight_id,
        distinct: true,
        select: fragment("ixway_work_context_values(?, ?)", i.work_context, ^key)

    (Repo.all(turns) ++ Repo.all(sessions))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  `options/1` read from the given keys' own requests since a time, through
  the turn each request served: the same join the request filter applies.
  """
  @spec options(dimension :: dimension(), key_ids :: [Ecto.UUID.t()], since :: DateTime.t()) :: [
          String.t()
        ]
  def options(dimension, key_ids, since) do
    key = Map.fetch!(@keys, dimension)

    Repo.all(
      from r in RequestRecord,
        join: lt in LabeledTurn,
        on: lt.turn_id == r.serving_turn_id,
        join: i in TurnInsight,
        on: i.id == lt.turn_insight_id,
        where: r.virtual_key_id in ^key_ids and r.requested_at >= ^since,
        distinct: true,
        select: fragment("ixway_work_context_values(?, ?)", i.work_context, ^key)
    )
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  @doc """
  Session-picker values from requests matching the page's scope, except its
  current choice of this dimension. Session summaries and unserved turn labels
  cannot supply a choice: the session list filters the requests' serving turns.
  The filter includes the window and, for Personal, the viewer's key custody.
  """
  @spec session_options(dimension :: atom(), filter :: Filter.t()) :: [String.t()]
  def session_options(dimension, %Filter{entity: :sessions} = filter) do
    key = Map.fetch!(@keys, dimension)

    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      left_join: s in Ixway.Observe.Session,
      as: :session,
      on: s.id == r.derived_session_id,
      left_join: ls in LabeledSession,
      on: ls.session_id == s.id,
      left_join: si in SessionInsight,
      as: :session_insight,
      on: si.id == ls.session_insight_id,
      join: lt in LabeledTurn,
      on: lt.turn_id == r.serving_turn_id,
      join: i in TurnInsight,
      on: i.id == lt.turn_insight_id,
      distinct: true,
      select: fragment("ixway_work_context_values(?, ?)", i.work_context, ^key)
    )
    |> Filter.Ecto.apply(Filter.drop(filter, dimension), Bindings.get(:sessions))
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  @doc "A request-spend partition, including unknown and multi-context combinations."
  @spec breakdown(filter :: Filter.t(), dimension :: dimension()) :: [
          %{
            value: String.t() | nil,
            requests: non_neg_integer(),
            cost_usd: Decimal.t() | nil,
            unpriced: non_neg_integer()
          }
        ]
  def breakdown(%Filter{} = filter, dimension) when is_map_key(@keys, dimension) do
    key = Map.fetch!(@keys, dimension)

    from(r in RequestRecord,
      as: :request,
      left_join: k in assoc(r, :virtual_key),
      as: :key,
      left_join: lt in LabeledTurn,
      on: lt.turn_id == r.serving_turn_id,
      left_join: i in TurnInsight,
      as: :context_insight,
      on: i.id == lt.turn_insight_id
    )
    |> Filter.Ecto.apply(filter, Bindings.get(:spend))
    |> group_by(selected_as(:work_context_value))
    |> select([request: r, context_insight: i], %{
      value:
        selected_as(
          fragment("ixway_work_context_values(?, ?)", i.work_context, ^key),
          :work_context_value
        ),
      requests: count(r.id),
      cost_usd: sum(r.cost_usd),
      unpriced: filter(count(r.id), r.unpriced)
    })
    |> Repo.all(telemetry_options: [work_context_spend: true])
    |> Enum.sort_by(&{is_nil(&1.value), &1.value})
  end
end
