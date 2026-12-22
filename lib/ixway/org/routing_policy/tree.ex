defmodule Ixway.Org.RoutingPolicy.Tree do
  @moduledoc """
  Routing policy as a tree (ADR-0249 decision 6): organization → project →
  team → person → key, each with its own default and the effective answer.

  Every effective answer is `Ixway.Org.RoutingPolicy.resolve/4`'s, combined
  with a key's own default by `Ixway.Gateway.RoutingPolicy.default_for/2`,
  the rule the request path's lookup goes through. A key's row is that
  key's answer. A person's, team's or project's row is the answer a key
  would get with no default of its own, bound to that person, or to a
  person placed in that team, or in a new team at the top of that project;
  each is resolved by placing exactly that key or person in the loaded rows,
  so no level's answer is a second copy of the rule. The organization's row
  is its own default.

  A default naming no profile is marked dangling on the row that set it, and
  every row whose answer it is says the request goes to the model the client
  asked for (ADR-0086 decision 6).

  Off the request path: it reads the org model and the keys from Postgres.
  """

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys, ProfileAccess, Registry}
  alias Ixway.Gateway.RoutingPolicy, as: Projected
  alias Ixway.Org
  alias Ixway.Org.{Mapping, Membership, Principal, RoutingPolicy, Unit}
  alias Ixway.Repo

  # Placeholders for the key, person and team a row's answer is resolved
  # for. Shaped like UUIDs, as the resolution's types ask, but in the nil
  # UUID's range, which `Ecto.UUID.generate/0` never produces, so none can
  # collide with a stored row.
  @key "00000000-0000-0000-0000-00000000000a"
  @person "00000000-0000-0000-0000-00000000000b"
  @team "00000000-0000-0000-0000-00000000000c"
  @since ~U[1970-01-01 00:00:00.000000Z]

  @type result :: {:profile, String.t()} | {:dangling, String.t()} | :requested_model

  @type row :: %{
          kind: :organization | :project | :team | :person | :key,
          id: Ecto.UUID.t(),
          name: String.t(),
          depth: non_neg_integer(),
          project_id: Ecto.UUID.t() | nil,
          own: String.t() | nil,
          locked: boolean(),
          dangling: boolean(),
          active: boolean(),
          effective: result(),
          via: atom() | nil,
          set_by: Ecto.UUID.t() | nil
        }

  @doc "Every row of the tree, in reading order."
  @spec rows(at :: DateTime.t()) :: [row()]
  def rows(at \\ DateTime.utc_now()) do
    keys =
      Repo.all(from k in Key, where: k.status == "active", order_by: [k.name, k.id])
      |> Enum.group_by(& &1.project_id)

    projects =
      Repo.all(from p in Project, where: p.status == "active")
      |> Enum.sort_by(&{&1.id != Project.default_id(), &1.name})

    organization = RoutingPolicy.organization_unit()

    organization_rows(organization) ++
      Enum.flat_map(projects, &project_rows(&1, Map.get(keys, &1.id, []), organization, at))
  end

  defp organization_rows(nil), do: []

  defp organization_rows(%Unit{} = unit) do
    own = blank(unit.default_intent)

    [
      %{
        kind: :organization,
        id: unit.id,
        name: unit.name,
        depth: 0,
        project_id: unit.project_id,
        own: own,
        locked: unit.default_intent_override == true and own != nil,
        dangling: RoutingPolicy.dangling?(own),
        active: unit.status == "active",
        effective: result(own && {:ok, %{intent: own}}),
        via: own && :unit_default_intent,
        set_by: own && unit.id
      }
    ]
  end

  defp project_rows(project, keys, organization, at) do
    mapping = Org.mapping(project_id: project.id)
    levels = RoutingPolicy.levels_for(project.id)
    root = root_id(project, organization)
    own = blank(project.default_intent)

    project_row = %{
      kind: :project,
      id: project.id,
      name: project.name,
      depth: 1,
      project_id: project.id,
      own: own,
      locked: false,
      dangling: RoutingPolicy.dangling?(own),
      active: true,
      effective: nil,
      via: nil,
      set_by: nil
    }

    project_row = answer(project_row, team_member(mapping, %Unit{parent_id: root}), at, levels)

    teams =
      mapping.units
      |> Map.values()
      |> Enum.reject(&(&1.id == root and project.id == Project.default_id()))
      |> Enum.sort_by(& &1.path)

    placed =
      Map.new(mapping.principals, fn {id, _principal} ->
        {id, Org.unit_at(mapping, id, at)}
      end)

    bound = Enum.group_by(keys, &Mapping.lookup(mapping, "virtual_key", &1.id))

    team_rows =
      Enum.flat_map(teams, fn team ->
        depth = 2 + depth(team, project, organization)

        row =
          %{
            kind: :team,
            id: team.id,
            name: team.name,
            depth: depth,
            project_id: project.id,
            own: blank(team.default_intent),
            locked: team.default_intent_override == true and blank(team.default_intent) != nil,
            dangling: RoutingPolicy.dangling?(blank(team.default_intent)),
            active: team.status == "active",
            effective: nil,
            via: nil,
            set_by: nil
          }
          |> answer(team_member(mapping, team), at, levels)

        people =
          for {id, %Unit{id: unit_id}} <- placed, unit_id == team.id, do: mapping.principals[id]

        [row | people_rows(people, depth + 1, bound, mapping, project, at, levels)]
      end)

    # A person whose team is not drawn — none, or the organization root the
    # default project's tree hangs from — is drawn at the top of the project,
    # so every active key has a row.
    drawn = MapSet.new(teams, & &1.id)

    unplaced =
      for {id, unit} <- placed,
          is_nil(unit) or not MapSet.member?(drawn, unit.id),
          do: mapping.principals[id]

    [project_row | team_rows] ++
      people_rows(unplaced, 2, bound, mapping, project, at, levels) ++
      key_rows(Map.get(bound, nil, []), 2, mapping, project, at, levels)
  end

  defp people_rows(people, depth, bound, mapping, project, at, levels) do
    people
    |> Enum.sort_by(&{&1.display_name, &1.id})
    |> Enum.flat_map(fn principal ->
      own = blank(principal.default_intent)
      keys = Map.get(bound, principal.id, [])

      if folded?(principal, own, keys),
        do: key_rows(keys, depth, mapping, project, at, levels),
        else: person_rows(principal, own, keys, depth, mapping, project, at, levels)
    end)
  end

  # Every key is minted with a principal of its own (`Ixway.Org`'s per-key
  # seed), so a tree that drew each one would draw every key twice. A
  # non-human principal that sets no default and holds one key is that key.
  defp folded?(%Principal{kind: kind}, nil, [_key]) when kind != "human", do: true
  defp folded?(_principal, _own, _keys), do: false

  defp person_rows(principal, own, keys, depth, mapping, project, at, levels) do
    row =
      %{
        kind: :person,
        principal_kind: principal.kind,
        id: principal.id,
        name: principal.display_name,
        depth: depth,
        project_id: project.id,
        own: own,
        locked: principal.default_intent_override == true and own != nil,
        dangling: RoutingPolicy.dangling?(own),
        active: principal.status == "active",
        effective: nil,
        via: nil,
        set_by: nil
      }

    row = answer(row, bound_key(mapping, principal.id), at, levels)
    [row | key_rows(keys, depth + 1, mapping, project, at, levels)]
  end

  defp key_rows(keys, depth, mapping, project, at, levels) do
    Enum.map(keys, fn key ->
      own = blank(key.default_intent)
      projected = RoutingPolicy.resolve(key.id, mapping, at, levels)
      effective = Projected.default_for(key, projected)

      %{
        kind: :key,
        id: key.id,
        name: key.name,
        depth: depth,
        project_id: project.id,
        own: own,
        locked: false,
        dangling: RoutingPolicy.dangling?(own),
        active: true,
        effective: result(effective),
        via: via(effective),
        set_by: set_by(effective),
        key: key,
        project: project
      }
    end)
  end

  # A row's answer: what a key with no default of its own gets, resolved
  # against `mapping` with that key (and, for a team, a person) placed in it.
  defp answer(row, mapping, at, levels) do
    effective =
      Projected.default_for(
        %{id: @key, default_intent: nil},
        RoutingPolicy.resolve(@key, mapping, at, levels)
      )

    %{row | effective: result(effective), via: via(effective), set_by: set_by(effective)}
  end

  defp bound_key(mapping, principal_id),
    do: %{
      mapping
      | identities: Map.put(mapping.identities, {nil, "virtual_key", @key}, principal_id)
    }

  # A person with no default of their own, placed in `team` — or, for a
  # project's row, in a new team at the top of the project (`team.id` nil).
  defp team_member(mapping, %Unit{id: nil} = team),
    do: team_member(mapping, %Unit{team | id: @team, status: "active", path: "~"}, true)

  defp team_member(mapping, %Unit{} = team), do: team_member(mapping, team, false)

  defp team_member(mapping, team, synthetic?) do
    person = %Principal{id: @person, status: "active", project_id: mapping.project_id}

    membership = %Membership{
      principal_id: @person,
      org_unit_id: team.id,
      primary: true,
      valid_from: @since,
      valid_until: nil
    }

    units = if synthetic?, do: Map.put(mapping.units, @team, team), else: mapping.units

    %{
      bound_key(mapping, @person)
      | principals: Map.put(mapping.principals, @person, person),
        memberships: Map.put(mapping.memberships, @person, [membership]),
        units: units
    }
  end

  # The default project's single root is the organization, so a project's
  # top-level team hangs from it; another project's tree has its own roots.
  defp root_id(%Project{id: id}, %Unit{project_id: id} = organization), do: organization.id
  defp root_id(_project, _organization), do: nil

  defp depth(%Unit{path: path}, project, organization) do
    segments = path |> String.split("/") |> length()

    case root_id(project, organization) do
      nil -> segments - 1
      _root -> segments - 2
    end
  end

  defp result(nil), do: :requested_model
  defp result(:none), do: :requested_model

  defp result({:ok, %{intent: name}}) do
    if RoutingPolicy.dangling?(name), do: {:dangling, name}, else: {:profile, name}
  end

  defp via({:ok, %{level: level}}), do: level
  defp via(_none), do: nil

  # The id of the level that set the answer: a key, person, team,
  # organization or project, so a page can name where a row inherits from.
  defp set_by({:ok, %{subject_id: id}}), do: id
  defp set_by(_none), do: nil

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  ## Policies

  @typedoc """
  One routing policy as the page lists it: a result a plain model name can
  resolve to (a profile, a missing profile, or the client's own model), the
  levels whose own default names it and the keys whose answer it is.
  """
  @type policy :: %{
          name: String.t() | nil,
          result: result(),
          levels: [row()],
          keys: [row()],
          key_defaults: non_neg_integer(),
          overridden: non_neg_integer(),
          projects: non_neg_integer()
        }

  @doc """
  The tree grouped by policy: one entry per profile in `profiles`, per
  missing profile some level names, and one for the client's own model when
  any key gets it. `levels` are the organization, project, team and person
  rows whose own default names it (in reading order); `keys` are the key
  rows whose answer it is; `key_defaults` counts keys whose own default
  names it and `overridden` those of them an enforced level above beats.

  In memory over `rows/1`, so every answer is the tree's: no second copy of
  the descent.
  """
  @spec policies(rows :: [row()], profiles :: [String.t()]) :: [policy()]
  def policies(rows, profiles) do
    keys = Enum.group_by(for(%{kind: :key} = row <- rows, do: row), & &1.effective)

    levels =
      Enum.group_by(
        for(%{kind: kind, own: own} = row <- rows, kind != :key, own != nil, do: row),
        & &1.own
      )

    owned =
      Enum.group_by(for(%{kind: :key, own: own} = row <- rows, own != nil, do: row), & &1.own)

    named =
      (profiles ++ Map.keys(levels) ++ Map.keys(owned) ++ result_names(Map.keys(keys)))
      |> Enum.uniq()
      |> Enum.sort()

    entries =
      Enum.map(named, fn name ->
        result = result({:ok, %{intent: name}})
        own = Map.get(owned, name, [])

        policy(name, result, Map.get(levels, name, []), Map.get(keys, result, []),
          key_defaults: length(own),
          overridden: Enum.count(own, &(&1.effective != result))
        )
      end)

    case Map.get(keys, :requested_model, []) do
      [] -> entries
      unset -> entries ++ [policy(nil, :requested_model, [], unset, [])]
    end
  end

  defp policy(name, result, levels, keys, counts) do
    %{
      name: name,
      result: result,
      levels: levels,
      keys: keys,
      key_defaults: Keyword.get(counts, :key_defaults, 0),
      overridden: Keyword.get(counts, :overridden, 0),
      projects: keys |> Enum.uniq_by(& &1.project_id) |> length()
    }
  end

  defp result_names(results), do: for({_kind, name} <- results, do: name)

  @doc """
  How many active keys in `rows` may name profile `name` themselves
  (`Ixway.Gateway.ProfileAccess`): the key's allowlist, or its project's,
  and another project's built profile count against it.
  """
  @spec nameable(rows :: [row()], name :: String.t()) :: non_neg_integer()
  def nameable(rows, name) do
    Enum.count(rows, fn
      %{kind: :key, key: key, project: project} ->
        key
        |> Keys.effective(project)
        |> ProfileAccess.authorize(%{intent: %{name: name}})
        |> Kernel.==(:ok)

      _other ->
        false
    end)
  end

  ## Who reaches a profile

  @doc """
  Who reaches profile `name` (ADR-0249 decision 6): the keys whose
  effective default it is, the people and levels whose own default names it,
  and how many active keys may name it themselves
  (`Ixway.Gateway.ProfileAccess`).
  """
  @spec reach(rows :: [row()], name :: String.t()) :: map()
  def reach(rows, name) do
    keys = for %{kind: :key, effective: {:profile, ^name}} = row <- rows, do: row

    %{
      profile: name,
      exists: Registry.intent(name) != :error,
      keys: keys,
      people: for(%{kind: :person, own: ^name} = row <- rows, do: row),
      levels:
        for(
          %{kind: kind, own: ^name} = row <- rows,
          kind in [:organization, :project, :team],
          do: row
        ),
      nameable: nameable(rows, name)
    }
  end
end
