defmodule Ixway.Query.ModelTest do
  @moduledoc """
  The vocabulary and the per-dashboard bindings agree: every binding names a
  field of its entity, every field's options resolve, and every type carries
  the operator set the codec relies on.
  """

  use ExUnit.Case, async: true

  alias Ixway.Execution.Trace
  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Agent, RequestRecord, Session}
  alias Ixway.Observe.Classify
  alias Ixway.Observe.Extract.{LabeledTurn, SessionInsight, TurnInsight}
  alias Ixway.Query.{Bindings, Filter, Model}

  test "public typed inference can be selected in request filters" do
    assert "system_one" in Model.options(Model.field(:requests, :dialect))
    assert "system_one" in Model.options(Model.field(:requests, :egress_path))
  end

  test "every field declares ops its type accepts and a row key" do
    for entity <- Model.entities(), field <- Model.fields(entity) do
      assert field.ops == Model.ops_for(field.type)
      assert Enum.all?(field.ops, &(&1 in Filter.ops()))
      assert is_atom(field.row) and not is_nil(field.row)
      assert is_binary(field.description) and field.description != ""
      assert Model.field(entity, field.name) == field
    end
  end

  test "field names are unique within an entity and the time field exists" do
    for entity <- Model.entities() do
      names = entity |> Model.fields() |> Enum.map(& &1.name)
      assert names == Enum.uniq(names)
      assert Model.time_field(entity) in names
      assert Model.field(entity, Model.time_field(entity)).type == :timestamp
    end
  end

  test "core-resolvable option sources produce non-empty string lists" do
    for entity <- Model.entities(),
        field <- Model.fields(entity),
        match?({_kind, _}, field.options) and elem(field.options, 0) in [:static, :mfa] do
      options = Model.options(field)
      assert is_list(options), "#{entity}.#{field.name} options did not resolve"
      assert Enum.all?(options, &is_binary/1)
    end

    assert Model.options(Model.field(:requests, :key)) == nil
  end

  # `/turns` lists labeled turns; its dims are the turn's own label columns
  # plus the request-grain ones, bound to the request that opened the turn.
  test "the turns entity declares every dimension the index reads" do
    assert :turns in Model.entities()
    assert Model.time_field(:turns) == :requested_at

    for name <- [
          :id,
          :session,
          :activity,
          :domain,
          :keyword,
          :kind,
          :tool,
          :cluster,
          :recurrence,
          :key,
          :model,
          :backend,
          :org_unit,
          :principal
        ] do
      assert Model.field(:turns, name), "turns declares no #{name}"
      assert Bindings.column(Bindings.get(:turns), name), "turns binds no #{name}"
    end
  end

  # Personal forces the viewer's keys onto a filter as `key_id`. It is a
  # field of the model and a binding of the two dashboards, and it is published
  # nowhere a reader could name it: no view column, so neither the explorer nor
  # Ask can build a query on it.
  test "key_id is the request's key, bound for requests and sessions and not published" do
    for entity <- [:requests, :sessions] do
      field = Model.field(entity, :key_id)
      assert %{type: :uuid, row: :virtual_key_id} = field
      assert :in in field.ops
      assert Bindings.column(Bindings.get(entity), :key_id) == {:request, :virtual_key_id}
      refute Map.has_key?(Model.view(entity).columns, :key_id)
      refute Enum.any?(Model.queryable_fields(entity), &(&1.name == :key_id))
    end

    refute Model.field(:spend, :key_id)
  end

  test "the class list is the classifier's, so a new class gets its chip for free" do
    assert Model.options(Model.field(:requests, :request_class)) == Classify.classes()
    assert "ixway_extraction" in Classify.classes()
  end

  # Bindings are a projection of the model, never a second vocabulary. A
  # binding for a field the model does not declare, or on the wrong entity,
  # is exactly the drift two allowlists produce.
  test "every binding names a model field of its entity with a column of a compatible type" do
    for name <- Bindings.names() do
      bindings = Bindings.get(name)

      for {field_name, binding} <- bindings.fields do
        field = Model.field(bindings.entity, field_name)
        assert field, "#{name} binds #{field_name}, which #{bindings.entity} does not declare"
        assert is_atom(Bindings.required_binding(binding))

        case binding do
          {named, column} ->
            assert is_atom(named) and is_atom(column)

            assert column_type(named, column) in compatible_types(field.type),
                   "#{name}.#{field_name} binds #{named}.#{column} (#{inspect(column_type(named, column))}) to a #{field.type} field"

          # A computed clause takes (binding, field, op, value); a
          # correlated scope takes its args plus (op, value).
          %{clause: {module, function}} ->
            Code.ensure_loaded!(module)

            assert function_exported?(module, function, 4),
                   "#{name}.#{field_name} names #{inspect(module)}.#{function}/4, which does not exist"

          %{exists: {module, function, args}} ->
            Code.ensure_loaded!(module)

            assert function_exported?(module, function, length(args) + 2),
                   "#{name}.#{field_name} names #{inspect(module)}.#{function}/#{length(args) + 2}, which does not exist"
        end
      end

      {time_binding, time_column} = bindings.time
      assert column_type(time_binding, time_column) == :utc_datetime_usec

      for {field_name, tables} <- bindings.rollups do
        assert Map.has_key?(bindings.fields, field_name)
        assert Enum.all?(tables, &(&1 in [:ledger, :spend]))
      end
    end
  end

  # Ecto's declared column type on the schema each binding stands for.
  defp column_type(:request, column), do: RequestRecord.__schema__(:type, column)
  defp column_type(:key, column), do: Key.__schema__(:type, column)
  defp column_type(:session, column), do: Session.__schema__(:type, column)
  defp column_type(:session_insight, column), do: SessionInsight.__schema__(:type, column)
  defp column_type(:turn_insight, column), do: TurnInsight.__schema__(:type, column)
  defp column_type(:labeled_turn, column), do: LabeledTurn.__schema__(:type, column)
  defp column_type(:agent, column), do: Agent.__schema__(:type, column)
  defp column_type(:trace, column), do: Trace.__schema__(:type, column)

  defp compatible_types(:string), do: [:string]
  defp compatible_types(:enum), do: [:string]
  defp compatible_types(:prose), do: [:string]
  defp compatible_types(:integer), do: [:integer]
  defp compatible_types(:decimal), do: [:decimal]
  defp compatible_types(:boolean), do: [:boolean]
  defp compatible_types(:timestamp), do: [:utc_datetime_usec, :utc_datetime]
  defp compatible_types(:uuid), do: [:binary_id, Ecto.UUID]
end
