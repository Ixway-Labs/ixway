defmodule Ixway.Observe.Vocabulary do
  @moduledoc """
  The dimension-vocabulary audit: every stored
  value of a categorical column the dashboards filter by must be a value
  the filter vocabulary can name.

  `Ixway.Query.Model` declares an enum field's options as a constant —
  `Classify.classes/0`, the taxonomy's names, a static list — and
  `Ixway.Query.Bindings` says which column each dashboard binds it to.
  Nothing else holds the two together: the columns carry no CHECK, so a
  writer that mints a new spelling (a classifier rung, a taxonomy bump, a
  hand edit) leaves rows the bar cannot select and a chip that matches
  nothing while rows carry the value. That is exactly the shape of defect
  ADR-0015 exists for, so it is checked here against the stored rows
  rather than trusted from the constants.

  One check per distinct `(table, column)` the bindings reach — a column
  bound by several dashboards is read once — plus the work-product kind,
  which the bindings reach only through `EXISTS`. Request rows are scoped
  by `since`; the label tables are small and read whole. A `NULL` is not a
  value and is never a finding.
  """

  import Ecto.Query

  alias Ixway.Execution.Trace
  alias Ixway.Gateway.Key
  alias Ixway.Observe.Extract.{SessionInsight, TurnInsight, WorkProduct}
  alias Ixway.Observe.{RequestRecord, Session}
  alias Ixway.Query.{Bindings, Model}
  alias Ixway.Repo

  # A column the bindings reach only through a correlated scope, checked
  # against the field it stands for.
  @extra [{:sessions, :kind, WorkProduct, :kind}]

  @doc """
  Findings where a column's stored values fall outside the constant the
  registry names for its field.
  """
  @spec findings(since :: DateTime.t() | nil) :: [String.t()]
  def findings(since \\ nil) do
    (bound_columns() ++ extra_columns())
    |> Enum.uniq_by(fn {schema, column, _field} -> {schema, column} end)
    |> Enum.sort_by(fn {schema, column, _field} -> {schema.__schema__(:source), column} end)
    |> Enum.flat_map(fn {schema, column, field} -> check(schema, column, field, since) end)
  end

  @doc "The `(schema, column, field)` triples the audit reads, for the test that pins its coverage."
  @spec checked() :: [{module(), atom(), Model.Field.t()}]
  def checked do
    (bound_columns() ++ extra_columns())
    |> Enum.uniq_by(fn {schema, column, _field} -> {schema, column} end)
  end

  defp bound_columns do
    for name <- Bindings.names(),
        bindings = Bindings.get(name),
        {field_name, {binding, column}} <- bindings.fields,
        schema = schema(binding),
        field = Model.field(bindings.entity, field_name),
        field.type == :enum,
        Model.options(field) != nil,
        do: {schema, column, field}
  end

  defp extra_columns do
    for {entity, field_name, schema, column} <- @extra,
        field = Model.field(entity, field_name),
        do: {schema, column, field}
  end

  # The schema each named binding stands for; a binding this audit has no
  # table for (`:block`, `:labeled_turn`, `:agent`) carries no enum column.
  defp schema(:request), do: RequestRecord
  defp schema(:session), do: Session
  defp schema(:session_insight), do: SessionInsight
  defp schema(:turn_insight), do: TurnInsight
  defp schema(:key), do: Key
  defp schema(:trace), do: Trace
  defp schema(_binding), do: nil

  defp check(schema, column, field, since) do
    allowed = MapSet.new(Model.options(field))

    stored =
      from(row in schema,
        where: not is_nil(field(row, ^column)),
        distinct: true,
        select: field(row, ^column)
      )
      |> scope(schema, since)
      |> Repo.all()

    case Enum.reject(stored, &MapSet.member?(allowed, &1)) do
      [] ->
        []

      outside ->
        [
          "#{schema.__schema__(:source)}.#{column} holds #{length(outside)} value(s) the " <>
            "`#{field.name}` vocabulary cannot name: #{Enum.join(Enum.sort(outside), ", ")}"
        ]
    end
  end

  defp scope(query, RequestRecord, %DateTime{} = since),
    do: where(query, [row], row.requested_at >= ^since)

  defp scope(query, _schema, _since), do: query
end
