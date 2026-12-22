defmodule Ixway.Query.Roster do
  @moduledoc """
  What the query surface needs to know about the org tree, read from
  `ixq_org_units` on the query repo (ADR-0065, ADR-0068): each unit's
  parent, path and direct member count as of now.

  Two things use it. `expand/2` rewrites a filter before planning so the
  org model's two conventions hold on this execution path as they do on
  the dashboards: an `org_unit` clause selects the unit *and every unit
  beneath it* (`Ixway.Org.identity_clause/4` does the same), and the
  literal `Ixway.Org.unattributed_value/0` on a `principal` clause names
  the rows that resolve to nobody — `exists false` — rather than a uuid
  that would not cast. `Ixway.Query.Presenter` reads the member counts to
  fold units under ADR-0066's floor into their parents.

  Loaded once per run, never per row; nothing here touches `Ixway.Repo`.
  """

  import Ecto.Query

  alias Ixway.Org
  alias Ixway.Query.{Filter, Model, Scope}
  alias Ixway.Query.View.OrgUnits
  alias Ixway.QueryRepo

  @type unit :: %{
          id: Ecto.UUID.t(),
          project_id: Ecto.UUID.t(),
          parent_id: Ecto.UUID.t() | nil,
          path: String.t(),
          members: non_neg_integer()
        }
  @type t :: %{Ecto.UUID.t() => unit()}

  @doc "Every unit, keyed by id."
  @spec load() :: t()
  def load, do: load(Scope.universal())

  @doc "Loads the unit tree for the projects admitted by the supplied read scope."
  @spec load(scope :: Scope.t()) :: t()
  def load(scope) do
    query =
      from(u in OrgUnits,
        select: %{
          id: u.id,
          project_id: u.project_id,
          parent_id: u.parent_id,
          path: u.path,
          members: u.members
        }
      )

    query =
      if scope.projects == :all,
        do: query,
        else: from(u in query, where: u.project_id in ^scope.projects)

    case QueryRepo.read_transaction(fn -> QueryRepo.all(query) end) do
      {:ok, units} -> Map.new(units, &{&1.id, &1})
      {:error, error} -> raise error
    end
  end

  @doc "Whether a filter or a spec's group keys name a unit or a person, so a run knows to load the tree."
  @spec names?(fields :: [atom()], kind :: :org_unit | :principal) :: boolean()
  def names?(fields, kind), do: Enum.any?(fields, &(leaf_kind(&1) == kind))

  @doc "The org-model kind of a field name — its own or a joined one — or `nil`."
  @spec leaf_kind(field :: atom()) :: :org_unit | :principal | nil
  def leaf_kind(field) when is_atom(field) do
    case field |> Atom.to_string() |> String.split(".") |> List.last() do
      "org_unit" -> :org_unit
      "principal" -> :principal
      _other -> nil
    end
  end

  @doc """
  The filter with every `org_unit` clause widened to the unit's subtree and
  every `unattributed` principal literal turned into `exists false`.
  """
  @spec expand(spec_or_filter :: Ixway.Query.Spec.t() | Filter.t(), units :: t()) ::
          Ixway.Query.Spec.t() | Filter.t()
  def expand(%Filter{where: where} = filter, units) do
    %{filter | where: map_leaves(where, &rewrite(&1, units))}
  end

  def expand(%{filter: %Filter{} = filter} = spec, units),
    do: %{spec | filter: expand(filter, units)}

  defp rewrite({field, op, value} = leaf, units) do
    case leaf_kind(field) do
      :org_unit -> subtree_leaf(field, op, value, units)
      :principal -> unattributed_leaf(field, op, value)
      nil -> leaf
    end
  end

  defp subtree_leaf(field, :eq, id, units), do: {field, :in, subtree(id, units)}
  defp subtree_leaf(field, :neq, id, units), do: {field, :nin, subtree(id, units)}

  defp subtree_leaf(field, :in, ids, units),
    do: {field, :in, Enum.flat_map(ids, &subtree(&1, units))}

  defp subtree_leaf(field, :nin, ids, units),
    do: {field, :nin, Enum.flat_map(ids, &subtree(&1, units))}

  defp subtree_leaf(field, op, value, _units), do: {field, op, value}

  # A unit and every unit beneath it, by the materialized path; an unknown
  # id is itself, so a stale link finds nothing rather than everything.
  defp subtree(id, units) do
    case Map.get(units, id) do
      nil ->
        [id]

      %{path: path, project_id: project_id} ->
        prefix = path <> "/"

        for {uid, unit} <- units,
            unit.project_id == project_id,
            uid == id or String.starts_with?(unit.path, prefix),
            do: uid
    end
  end

  defp unattributed_leaf(field, :eq, value) do
    if value == Org.unattributed_value(), do: {field, :exists, false}, else: {field, :eq, value}
  end

  defp unattributed_leaf(field, :neq, value) do
    if value == Org.unattributed_value(), do: {field, :exists, true}, else: {field, :neq, value}
  end

  defp unattributed_leaf(field, :in, values) do
    case Enum.split_with(values, &(&1 == Org.unattributed_value())) do
      {[], _ids} -> {field, :in, values}
      {_none, []} -> {field, :exists, false}
      {_none, ids} -> {:or, [{field, :in, ids}, {field, :exists, false}]}
    end
  end

  defp unattributed_leaf(field, :nin, values) do
    case Enum.split_with(values, &(&1 == Org.unattributed_value())) do
      {[], _ids} -> {field, :nin, values}
      {_none, []} -> {field, :exists, true}
      {_none, ids} -> {:and, [{field, :nin, ids}, {field, :exists, true}]}
    end
  end

  defp unattributed_leaf(field, op, value), do: {field, op, value}

  defp map_leaves(nil, _fun), do: nil

  defp map_leaves({kind, children}, fun) when kind in [:and, :or],
    do: {kind, Enum.map(children, &map_leaves(&1, fun))}

  defp map_leaves({:not, node}, fun), do: {:not, map_leaves(node, fun)}
  defp map_leaves(leaf, fun), do: fun.(leaf)

  @doc "The fields a spec names, in its group keys and its filter, that the org model owns."
  @spec org_fields(spec :: Ixway.Query.Spec.t()) :: [{:org_unit | :principal, atom()}]
  def org_fields(%{from: entity, group_by: keys, filter: filter}) do
    (for(f when is_atom(f) <- keys, do: f) ++ Filter.fields(filter))
    |> Enum.uniq()
    |> Enum.flat_map(fn field ->
      case {leaf_kind(field), Model.field(entity, field)} do
        {nil, _field} -> []
        {_kind, nil} -> []
        {kind, _field} -> [{kind, field}]
      end
    end)
  end
end
