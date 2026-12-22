defmodule Ixway.Query.UnitScope do
  @moduledoc """
  ADR-0215 on the query surface: a unit-scoped reader's question is forced
  onto their granted units.

  `Ixway.Access.read_population/1` decides who is unit-scoped. For such a
  reader `force/2` ANDs `org_unit in <granted units and descendants>` onto the
  spec, so a row that resolves to no unit (*Unattributed*) is never in it.
  It never widens: the query still has to pass the project disclosure that
  `Ixway.Query.Scope` carries, and a reader with a unit grant and no project
  authority is refused there. Two things are refused here with a path rather
  than narrowed silently:

    * a spec whose entity has no `org_unit` to filter on, since its rows
      cannot be shown to be inside the unit;
    * a `where` that asks, by `eq`/`in`, for a unit outside the grant.

  Every other population (`:org`, projects, self) and every trusted system
  scope is returned unchanged.
  """

  alias Ixway.Access
  alias Ixway.Query.{Filter, Model, Problem, Scope, Spec}

  @doc "The spec bound to the scope's unit population, or the problems that refuse it."
  @spec force(spec :: Spec.t(), scope :: Scope.t()) :: {:ok, Spec.t()} | {:error, [Problem.t()]}
  def force(spec, %Scope{system: true}), do: {:ok, spec}
  def force(spec, %Scope{caller: nil}), do: {:ok, spec}

  def force(%Spec{} = spec, %Scope{caller: caller}) do
    case Access.read_population(caller) do
      {:units, ids} -> bind(spec, ids)
      _other -> {:ok, spec}
    end
  end

  defp bind(_spec, []),
    do: refuse("scope", "Your account has no unit grant that is currently live.")

  defp bind(%Spec{from: entity} = spec, ids) do
    cond do
      not Enum.any?(Model.queryable_fields(entity), &(&1.name == :org_unit)) ->
        refuse(
          "from",
          "#{entity} cannot be limited to your units, so it is not available to a unit-scoped reader."
        )

      outside = outside_grant(spec.filter, ids) ->
        refuse("where", "unit #{outside} is outside your granted units.")

      true ->
        {:ok, %{spec | filter: Filter.put(spec.filter, {:org_unit, :in, ids})}}
    end
  end

  defp refuse(path, message), do: {:error, [Problem.new(path, message)]}

  # The first unit an eq/in clause names that the grant does not cover.
  defp outside_grant(%Filter{where: where}, ids), do: find_outside(where, MapSet.new(ids))

  defp find_outside(nil, _ids), do: nil

  defp find_outside({kind, children}, ids) when kind in [:and, :or],
    do: Enum.find_value(children, &find_outside(&1, ids))

  defp find_outside({:not, _node}, _ids), do: nil

  defp find_outside({:org_unit, :eq, id}, ids), do: unless(MapSet.member?(ids, id), do: id)

  defp find_outside({:org_unit, :in, values}, ids),
    do: Enum.find(values, &(not MapSet.member?(ids, &1)))

  defp find_outside(_leaf, _ids), do: nil
end
