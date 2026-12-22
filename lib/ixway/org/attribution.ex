defmodule Ixway.Org.Attribution do
  @moduledoc "Resolves frozen request identities and builds matching query predicates within project boundaries."

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Gateway.Key
  alias Ixway.Org.{Mapping, Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Repo

  @typedoc """
  A ledger identity: the raw claims a request carried. Blank components are
  `nil`. `Ixway.Observe.Spend.identity_value/5` stores the occurrence's frozen
  project and raw claims; `parse_identity/1` also reads legacy four-part values.
  """
  @type identity :: %{
          optional(:project_id) => String.t() | nil,
          optional(:key_id) => String.t() | nil,
          optional(:account_uuid) => String.t() | nil,
          optional(:asserted_user) => String.t() | nil,
          optional(:application) => String.t() | nil
        }

  @type resolution :: {:principal, Ecto.UUID.t()} | :unattributed

  ## Resolution

  @doc """
  The principal a ledger identity attributes to, or `:unattributed`.

  Pure: takes the mapping rather than querying, so a read resolves thousands
  of rows against one load. Accepts the composite string the rollup stores
  as well as the map.
  """
  @spec resolve(identity() | String.t() | nil, Mapping.t()) :: resolution()
  def resolve(composite, mapping) when is_binary(composite) or is_nil(composite),
    do: composite |> parse_identity() |> resolve(mapping)

  def resolve(%{} = identity, %Mapping{project_mappings: projects}) when is_map(projects) do
    case projects[identity[:project_id]] do
      %Mapping{} = project -> resolve(identity, project)
      _ -> :unattributed
    end
  end

  def resolve(%{} = identity, %Mapping{} = mapping) do
    case resolve_principal(identity, mapping) do
      nil -> :unattributed
      id -> {:principal, id}
    end
  end

  defp resolve_principal(identity, mapping) do
    if in_mapping_project?(identity, mapping) do
      Mapping.lookup(mapping, "asserted_user", identity[:asserted_user], identity[:key_id]) ||
        Mapping.lookup(mapping, "account_uuid", identity[:account_uuid], identity[:key_id]) ||
        Mapping.lookup(mapping, "virtual_key", identity[:key_id]) ||
        Mapping.lookup(mapping, "application", identity[:application], identity[:key_id])
    end
  end

  defp in_mapping_project?(identity, mapping) do
    source_project =
      if Map.has_key?(identity, :project_id),
        do: identity[:project_id],
        else: mapping.key_projects[identity[:key_id]] || Project.default_id()

    is_nil(mapping.project_id) or source_project == mapping.project_id
  end

  @doc """
  Splits `v2:project|key|account|user|application` into frozen project custody
  and claims. Legacy `key|account|user|application` values retain their old map
  shape; a missing application tail reads blank. A global reporting mapping
  cannot attribute legacy values without independently proved project custody.
  """
  @spec parse_identity(String.t() | nil) :: identity()
  def parse_identity(nil),
    do: %{key_id: nil, account_uuid: nil, asserted_user: nil, application: nil}

  def parse_identity("v2:" <> snapshot) do
    case String.split(snapshot, "|", parts: 2) do
      [project, identity] -> Map.put(parse_identity(identity), :project_id, blank_to_nil(project))
      _ -> Map.put(parse_identity(nil), :project_id, nil)
    end
  end

  def parse_identity(composite) when is_binary(composite) do
    [key, account, user, application] =
      case String.split(composite, "|", parts: 4) do
        [_key, _account, _user, _application] = parts -> parts
        parts -> parts ++ List.duplicate("", 4 - length(parts))
      end

    %{
      key_id: blank_to_nil(key),
      account_uuid: blank_to_nil(account),
      asserted_user: blank_to_nil(user),
      application: blank_to_nil(application)
    }
  end

  @doc "The unit a principal's primary membership placed it in at `at`, if any."
  @spec unit_at(Mapping.t(), Ecto.UUID.t(), DateTime.t()) :: Unit.t() | nil
  def unit_at(%Mapping{} = mapping, principal_id, %DateTime{} = at) do
    mapping.memberships
    |> Map.get(principal_id, [])
    |> Enum.find(&(&1.primary and Membership.in_force?(&1, at)))
    |> case do
      nil -> nil
      membership -> Map.get(mapping.units, membership.org_unit_id)
    end
  end

  @unattributed "unattributed"

  @doc "The `principal` filter value that names requests resolving to nobody."
  @spec unattributed_value() :: String.t()
  def unattributed_value, do: @unattributed

  @doc """
  `resolve/2` as a WHERE clause: the `dynamic/2` over `binding` (the
  request row) that selects exactly the requests a `principal` or `org_unit`
  filter attributes to — `Ixway.Query.Bindings` names this for both fields.

  The precedence is the one `resolve/2` applies, spelled as SQL over the
  row's own identity columns — asserted user, account, key, application —
  so a shared key still attributes an asserted request to its person. A
  row is P's at tier *i* when its tier-*i* claim is bound to P and no
  higher tier's claim is bound to anyone:

      asserted_user IN (users of P)
      OR (asserted_user ∉ anyone's AND account_uuid IN (accounts of P))
      OR (asserted_user ∉ anyone's AND account_uuid ∉ anyone's
          AND virtual_key_id IN (keys of P))
      OR (… AND virtual_key_id ∉ anyone's AND application_name IN (applications of P))

  where P is the set of principals the clause names — one principal, a
  list, or every principal placed in a unit or beneath it (`org_unit` is
  recursive by default) and "∉ anyone's" reads NULL as true. `#{@unattributed}`
  is the complement: no valid binding on any column. Placement in a unit is as of **now**, the way
  `Ixway.Org.tree/1` and `Ixway.Org.roster/1` read it — a chip saying "Engineering" means the
  people in Engineering today, and a person who moved carries their history
  with them; `Ixway.Org.spend/2` places by the bucket's hour because a rollup can.

  `neq`, `nin` and `exists false` are the negation of their positive forms.
  `Ixway.Org.IdentityClauseTest` holds this to `resolve/2` over a seeded
  corpus.
  """
  @spec identity_clause(
          binding :: atom(),
          field :: :principal | :org_unit,
          op :: Ixway.Query.Filter.op(),
          value :: term()
        ) :: Ecto.Query.dynamic_expr()
  def identity_clause(binding, field, op, value) do
    case op do
      :neq ->
        dynamic(not (^identity_clause(binding, field, :eq, value)))

      :nin ->
        dynamic(not (^identity_clause(binding, field, :in, value)))

      _ ->
        identity_projects(field, op, value)
        |> Enum.reduce(dynamic(fragment("false")), fn project_id, acc ->
          selected = identity_clause(binding, field, op, value, mapping(project_id: project_id))
          dynamic(^acc or ^selected)
        end)
    end
  end

  defp identity_projects(_field, :exists, _value),
    do: Repo.all(from p in Project, select: p.id)

  defp identity_projects(field, op, value) do
    values = if op == :in, do: value, else: [value]

    if "unattributed" in values do
      Repo.all(from p in Project, select: p.id)
    else
      projects_for_identities(field, values)
    end
  end

  defp projects_for_identities(field, values) do
    ids = Enum.flat_map(values, &cast_identity_id/1)
    schema = if field == :principal, do: Principal, else: Unit
    Repo.all(from row in schema, where: row.id in ^ids, select: row.project_id, distinct: true)
  end

  defp cast_identity_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> [id]
      _ -> []
    end
  end

  @doc "Builds a principal or unit predicate using an already loaded directory."
  @spec identity_clause(
          binding :: atom(),
          field :: :principal | :org_unit,
          op :: atom(),
          value :: term(),
          mapping :: Mapping.t()
        ) ::
          Ecto.Query.dynamic_expr()
  def identity_clause(binding, field, :neq, value, %Mapping{project_mappings: projects} = mapping)
      when is_map(projects),
      do: dynamic(not (^identity_clause(binding, field, :eq, value, mapping)))

  def identity_clause(binding, field, :nin, value, %Mapping{project_mappings: projects} = mapping)
      when is_map(projects),
      do: dynamic(not (^identity_clause(binding, field, :in, value, mapping)))

  def identity_clause(binding, field, op, value, %Mapping{project_mappings: projects})
      when is_map(projects) do
    Enum.reduce(projects, dynamic(fragment("false")), fn {_id, project}, acc ->
      dynamic(^acc or ^identity_clause(binding, field, op, value, project))
    end)
  end

  def identity_clause(binding, field, op, value, %Mapping{} = mapping) do
    clause = resolution_clause(binding, field, op, value, mapping)
    project_clause = mapping_project_clause(binding, mapping)
    dynamic(^project_clause and ^clause)
  end

  defp resolution_clause(binding, field, op, value, mapping) do
    case op do
      :neq -> dynamic(not (^identity_clause(binding, field, :eq, value, mapping)))
      :nin -> dynamic(not (^identity_clause(binding, field, :in, value, mapping)))
      :exists -> exists_clause(binding, field, value, mapping)
      :eq -> select_clause(binding, field, [value], mapping)
      :in -> select_clause(binding, field, value, mapping)
    end
  end

  defp mapping_project_clause(binding, mapping) do
    # Prefer immutable request ownership. Historical nil rows use their
    # frozen key project, or the legacy default when the key no longer exists.
    project_id = mapping.project_id || Project.default_id()
    legacy_project = legacy_mapping_project_clause(binding, mapping, project_id)

    dynamic(
      [{^binding, r}],
      (not is_nil(r.project_id) and r.project_id == ^project_id) or
        (is_nil(r.project_id) and ^legacy_project)
    )
  end

  defp legacy_mapping_project_clause(_binding, %{key_ids: nil}, _project_id),
    do: dynamic(fragment("true"))

  defp legacy_mapping_project_clause(binding, mapping, project_id) do
    keys = MapSet.to_list(mapping.key_ids)
    known = Map.keys(mapping.key_projects)
    fallback = project_id == Project.default_id()

    dynamic(
      [{^binding, r}],
      (not is_nil(r.virtual_key_id) and r.virtual_key_id in ^keys) or
        (^fallback and (is_nil(r.virtual_key_id) or r.virtual_key_id not in ^known))
    )
  end

  # `exists true` is "attributed to somebody" — for a unit, somebody placed
  # in any unit — and `exists false` is unattributed either way.
  defp exists_clause(binding, :principal, true, mapping),
    do: principals_clause(binding, Map.keys(mapping.principals), mapping)

  defp exists_clause(binding, :org_unit, true, mapping),
    do: principals_clause(binding, placed_principals(mapping), mapping)

  defp exists_clause(binding, _field, false, mapping), do: unattributed_clause(binding, mapping)

  defp select_clause(binding, :principal, values, mapping) do
    {unattributed, ids} = Enum.split_with(values, &(&1 == @unattributed))

    attributed =
      principals_clause(binding, Enum.filter(ids, &Map.has_key?(mapping.principals, &1)), mapping)

    if unattributed == [] do
      attributed
    else
      dynamic(^attributed or ^unattributed_clause(binding, mapping))
    end
  end

  defp select_clause(binding, :org_unit, unit_ids, mapping) do
    units = unit_ids |> Enum.flat_map(&subtree(&1, mapping)) |> MapSet.new()
    now = DateTime.utc_now()

    principals =
      for {id, _principal} <- mapping.principals,
          unit = unit_at(mapping, id, now),
          MapSet.member?(units, unit.id),
          do: id

    principals_clause(binding, principals, mapping)
  end

  @doc "Lists the unit and its descendants within its project, or no IDs for an unknown unit."
  @spec subtree(unit_id :: Ecto.UUID.t(), mapping :: Mapping.t()) :: [Ecto.UUID.t()]
  def subtree(unit_id, mapping) do
    case Map.get(mapping.units, unit_id) do
      nil ->
        []

      unit ->
        prefix = unit.path <> "/"

        for {id, candidate} <- mapping.units,
            candidate.project_id == unit.project_id,
            id == unit.id or String.starts_with?(candidate.path, prefix),
            do: id
    end
  end

  defp placed_principals(mapping) do
    now = DateTime.utc_now()
    for {id, _principal} <- mapping.principals, unit_at(mapping, id, now), do: id
  end

  # The identity kinds in `resolve/2`'s order; each is a column of the
  # request row (`bound_clause/3`, `free_clause/3`).
  @tiers ["asserted_user", "account_uuid", "virtual_key", "application"]

  defp principals_clause(_binding, [], _mapping), do: dynamic(fragment("false"))

  defp principals_clause(binding, principal_ids, mapping) do
    chosen = MapSet.new(principal_ids)

    @tiers
    |> Enum.with_index()
    |> Enum.map(fn {kind, index} ->
      mine = identity_values(mapping, kind, &MapSet.member?(chosen, &1))

      @tiers
      |> Enum.take(index)
      |> Enum.reduce(bound_clause(binding, kind, mine, anyone(mapping, kind)), fn higher, acc ->
        dynamic(^acc and ^free_clause(binding, higher, anyone(mapping, higher)))
      end)
    end)
    |> Enum.reduce(fn tier, acc -> dynamic(^acc or ^tier) end)
  end

  defp unattributed_clause(binding, mapping) do
    @tiers
    |> Enum.map(&free_clause(binding, &1, anyone(mapping, &1)))
    |> Enum.reduce(fn tier, acc -> dynamic(^acc and ^tier) end)
  end

  defp anyone(mapping, kind), do: identity_values(mapping, kind, fn _id -> true end)

  # Guarded so every clause is a boolean on every row: `NULL IN (…)` is
  # NULL, and a NULL under `NOT` — the `neq` form — would drop the row
  # instead of keeping it. `bound` is "this claim is one of `values`";
  # `free` is "this claim is absent or bound to nobody in `values`".
  defp bound_clause(binding, kind, values, all_values \\ nil) do
    groups = Enum.group_by(values, &elem(&1, 0), &elem(&1, 1))
    all_values = all_values || values
    overrides = Enum.reject(all_values, &is_nil(elem(&1, 0)))

    project_claim = value_clause(binding, kind, Map.get(groups, nil, []))
    project_claim = dynamic(^project_claim and not (^source_claims(binding, kind, overrides)))
    scoped = source_claims(binding, kind, Enum.reject(values, &is_nil(elem(&1, 0))))
    dynamic(^project_claim or ^scoped)
  end

  defp source_claims(binding, kind, values) do
    values
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.reduce(dynamic(fragment("false")), fn {key_id, claims}, acc ->
      selected = value_clause(binding, kind, claims)

      dynamic(
        [{^binding, r}],
        ^acc or (not is_nil(r.virtual_key_id) and r.virtual_key_id == ^key_id and ^selected)
      )
    end)
  end

  defp value_clause(binding, "asserted_user", values),
    do: dynamic([{^binding, r}], not is_nil(r.asserted_user) and r.asserted_user in ^values)

  defp value_clause(binding, "account_uuid", values),
    do: dynamic([{^binding, r}], not is_nil(r.account_uuid) and r.account_uuid in ^values)

  defp value_clause(binding, "virtual_key", values),
    do:
      dynamic(
        [{^binding, r}],
        not is_nil(r.virtual_key_id) and type(r.virtual_key_id, Ecto.UUID) in ^values
      )

  defp value_clause(binding, "application", values),
    do:
      dynamic(
        [{^binding, r}],
        not is_nil(r.application_name) and r.application_name in ^values
      )

  defp free_clause(binding, kind, values), do: dynamic(not (^bound_clause(binding, kind, values)))

  defp identity_values(%Mapping{identities: identities}, kind, keep?) do
    for {{key_id, ^kind, value}, principal_id} <- identities,
        keep?.(principal_id),
        do: {key_id, value}
  end

  @doc """
  Loads the currently valid identities, every principal, every membership
  (closed ones included — history places by the unit in force at its hour)
  and every unit, once.
  """
  @spec mapping(opts :: [project_id: Ecto.UUID.t()]) :: Mapping.t()
  def mapping(opts \\ []) do
    project_id = Keyword.get(opts, :project_id, Project.default_id())

    principals = Repo.all(from p in Principal, where: p.project_id == ^project_id)
    principal_ids = Enum.map(principals, & &1.id)

    identities =
      Repo.all(
        from i in PrincipalIdentity,
          where: i.principal_id in ^principal_ids and is_nil(i.valid_until)
      )

    memberships = Repo.all(from m in Membership, where: m.principal_id in ^principal_ids)
    units = Repo.all(from u in Unit, where: u.project_id == ^project_id)

    key_projects = Repo.all(from k in Key, select: {k.id, k.project_id}) |> Map.new()
    keys = for {id, ^project_id} <- key_projects, do: id

    %{
      Mapping.new(identities, principals, memberships, units)
      | project_id: project_id,
        key_ids: MapSet.new(keys),
        key_projects: key_projects
    }
  end

  @doc "Trusted deployment-wide reporting mapping, preserving each occurrence's project namespace."
  @spec global_mapping() :: Mapping.t()
  def global_mapping do
    identities = Repo.all(from i in PrincipalIdentity, where: is_nil(i.valid_until))
    principals = Repo.all(Principal)
    memberships = Repo.all(Membership)
    units = Repo.all(Unit)
    key_projects = Repo.all(from k in Key, select: {k.id, k.project_id}) |> Map.new()
    Mapping.global(identities, principals, memberships, units, key_projects)
  end

  @doc "Selects at most one unclaimed identity per occurrence, preferring person claims."
  @spec unclaimed_claim(identity :: identity(), mapping :: Mapping.t()) ::
          {String.t(), String.t()} | nil
  def unclaimed_claim(identity, mapping) do
    project =
      case mapping.project_mappings do
        nil -> mapping
        by_project -> by_project[identity[:project_id]] || Mapping.new([], [], [], [])
      end

    cond do
      not in_mapping_project?(identity, project) ->
        nil

      unclaimed?(project, "asserted_user", identity) ->
        {"asserted_user", identity.asserted_user}

      unclaimed?(project, "account_uuid", identity) ->
        {"account_uuid", identity.account_uuid}

      resolve_principal(identity, project) == nil ->
        fallback_claim(identity)

      true ->
        nil
    end
  end

  defp unclaimed?(mapping, kind, identity) do
    value = identity[String.to_existing_atom(kind)]
    value not in [nil, ""] and Mapping.lookup(mapping, kind, value, identity[:key_id]) == nil
  end

  defp fallback_claim(%{application: app}) when app not in [nil, ""], do: {"application", app}
  defp fallback_claim(%{key_id: key}) when key not in [nil, ""], do: {"virtual_key", key}
  defp fallback_claim(_identity), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
