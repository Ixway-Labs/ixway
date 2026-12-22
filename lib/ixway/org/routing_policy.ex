defmodule Ixway.Org.RoutingPolicy do
  @moduledoc """
  Projects the org model's routing defaults into `Ixway.Gateway.RoutingPolicy`
  (ADR-0086 decision 3).

  Everything here reads Postgres, and `.reach.exs` forbids exactly that under
  `Ixway.Gateway.*` — and forbids reaching `Ixway.Org` from a request-path
  module at all. What crosses back into the gateway is `warm/0` calling
  `Ixway.Gateway.RoutingPolicy.replace_all/1`: an ETS write, which those rules
  never touched. The arrangement is `Ixway.Capabilities.warm/0`'s, a third
  time, and it adds no `except` entry.

  ## The resolution

  The descent is key → principal → team → project → organization (ADR-0250
  decision 4). For each active virtual key, in its own project's tree:

    1. the key's currently valid `virtual_key` identity names a principal —
       the *credential's* principal, never the asserted user (ADR-0086
       decision 2). A retired principal contributes nothing. Without one,
       only the project level (step 7) can answer;
    2. the principal's **primary** membership in force *now* places it in a
       team, and the chain goes up `parent_id` from there. In the default
       project the chain's root is the **organization**; a key in another
       project reaches the organization (the default project's single root)
       the same way, through a team of its own tree;
    3. the organization's default, if it is locked (`default_intent_override`),
       then the **highest** locked team — among locked defaults the least
       specific wins (ADR-0090 decision 2). Level `:unit`, `override: true`;
    4. the principal's default if it is locked. Level `:principal`,
       `override: true`;
    5. the principal's default — level `:principal`;
    6. the nearest **active** team carrying a default; a retired team
       supplies nothing but does not stop the walk. Level `:unit`, recording
       the unit that supplied the intent;
    7. the key's **project's** default — level `:project`, recording the
       project id. A key's project is the key's own, whatever tree its
       principal's team sits in;
    8. the organization's default — level `:unit`.

  The key's own `default_intent` is not this module's concern — it lives on
  the key and the plug reads it, between steps 4 and 5 — but the entry's
  `override` flag is what tells the plug whether to let it win (ADR-0090
  decision 3). Without a project or an organization, the order is exactly
  ADR-0086's and ADR-0090's.

  A secondary (dotted-line) membership is ignored, and a membership outside
  its effective dates is not in force — both fall out of
  `Ixway.Org.unit_at/3`, which is the same function attribution places a
  spend bucket with, so routing and attribution agree about where someone is.

  ## Existence is a request-time question

  The projection carries intent *names*. It never asks
  `Ixway.Gateway.Registry` whether one is configured, for the reason the key
  column gives: intents are reloadable config, and a name that resolves to
  nothing must fail open on the hot path — visibly, once per node — rather
  than vanish from a projection an operator cannot see.

  `resolve/3` and `entries/3` are pure over loaded rows so the precedence
  above is testable without a database.
  """

  import Ecto.Query

  require Logger

  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys, ProfileAccess, Registry, RoutingPolicy}
  alias Ixway.Org
  alias Ixway.Org.{Mapping, Principal, Unit}
  alias Ixway.Repo

  @doc """
  Projects and installs, replacing this node's table.

  Never raises: a failure logs and leaves the table as it was, the way the
  capability warm does. At boot that means empty, which is the OSS default —
  no key has a default below itself and nothing changes.
  """
  @spec warm() :: :ok | {:error, :no_owner | Exception.t()}
  def warm do
    # The owner must be alive first. `RoutingPolicy.ensure_table/0` runs
    # `:ets.new` in the *calling* process, and this runs in an unlinked task —
    # so projecting into a table whose owner has died would make the task the
    # owner, and the table would go with it milliseconds later. It latches:
    # the restarted owner's own `ensure_table/0` cannot tell "already exists"
    # from "I made it", so it would adopt nothing and never learn, and every
    # request would read `:none` forever while `warm/0` kept answering `:ok`.
    # Skipping costs at most one sweep.
    case Process.whereis(RoutingPolicy) do
      nil ->
        Logger.warning("routing policy warm skipped: #{inspect(RoutingPolicy)} is not running")
        {:error, :no_owner}

      _owner ->
        project() |> RoutingPolicy.replace_all()
    end
  rescue
    exception ->
      Logger.warning("routing policy warm failed: #{Exception.message(exception)}")
      {:error, exception}
  end

  @doc """
  Every `{key_id, entry}` an active key resolves to, read from Postgres.

  Every project's keys, each resolved against its own project's tree
  (ADR-0065: one tree per project) and its own project's default. Keys with
  no default below them are absent rather than present-and-nil: the
  gateway's miss is the answer.
  """
  @spec project(at :: DateTime.t()) :: [{Ecto.UUID.t(), RoutingPolicy.entry()}]
  def project(at \\ DateTime.utc_now()) do
    keys =
      Repo.all(from k in Key, where: k.status == "active", select: {k.project_id, k.id})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    projects =
      Repo.all(from p in Project, where: p.id in ^Map.keys(keys)) |> Map.new(&{&1.id, &1})

    organization = organization_unit()

    keys
    |> Enum.sort()
    |> Enum.flat_map(fn {project_id, key_ids} ->
      entries(key_ids, Org.mapping(project_id: project_id), at, %{
        project: projects[project_id],
        organization: if(project_id == Project.default_id(), do: :root, else: organization)
      })
    end)
  end

  @doc """
  The organization level for keys outside the default project: the default
  project's tree root, when that tree has exactly one. A forest names no
  organization, so its keys' descent stops at their project.
  """
  @spec organization_unit() :: Unit.t() | nil
  def organization_unit do
    default = Project.default_id()

    case Repo.all(from u in Unit, where: u.project_id == ^default and is_nil(u.parent_id)) do
      [root] -> root
      _none_or_several -> nil
    end
  end

  @doc "The projection, pure over loaded rows."
  @spec entries([Ecto.UUID.t()], Mapping.t(), DateTime.t(), levels()) :: [
          {Ecto.UUID.t(), RoutingPolicy.entry()}
        ]
  def entries(key_ids, %Mapping{} = mapping, %DateTime{} = at, levels \\ %{}) do
    Enum.flat_map(key_ids, fn key_id ->
      case resolve(key_id, mapping, at, levels) do
        {:ok, entry} -> [{key_id, entry}]
        :none -> []
      end
    end)
  end

  @typedoc """
  The levels above the key's own tree (ADR-0250 decision 4). `project` is
  the key's project. `organization` is `:root` when the key's own tree is
  the organization's, so the root of its team chain is the organization; a
  unit when the organization is another tree's root; nil for none. Without
  either, the descent is ADR-0086's and ADR-0090's alone.
  """
  @type levels :: %{
          optional(:project) => Project.t() | nil,
          optional(:organization) => :root | Unit.t() | nil
        }

  @doc """
  The effective default one key resolves to, pure over loaded rows.

  First answer wins: the organization's locked default; the highest locked
  team; the person's locked default; the person's default; the nearest
  team's; the project's; the organization's. The key's own default sits
  between the locks and the person, and is the plug's (the entry's
  `override` flag says whether it may win). The person and team levels need
  the key bound to an active principal, and the organization is reached
  through the principal's team, as it always was; the project level is the
  key's project's and applies to every key in it.
  """
  @spec resolve(Ecto.UUID.t(), Mapping.t(), DateTime.t(), levels()) ::
          {:ok, RoutingPolicy.entry()} | :none
  def resolve(key_id, %Mapping{} = mapping, %DateTime{} = at, levels \\ %{}) do
    project = levels[:project]

    case principal(key_id, mapping) do
      %Principal{} = principal ->
        {teams, organization} = chain(principal, mapping, at, levels[:organization])

        # A `with` with no `else`: the first clause that does not match
        # `:none` is the answer.
        with :none <- unit_override([organization | Enum.reverse(teams)], principal),
             :none <- principal_override(principal),
             :none <- principal_default(principal),
             :none <- unit_default(teams, principal),
             :none <- project_default(project, principal.id),
             do: organization_default(organization, principal)

      nil ->
        project_default(project, nil)
    end
  end

  ## Explaining one key

  @typedoc """
  One piece of an explanation's sentence: words, or a profile's name, which
  a page sets in mono and a reader can follow.
  """
  @type segment :: {:text, String.t()} | {:profile, String.t()}

  @typedoc """
  Why a key routes where it does (ADR-0249 decision 6).

    * `levels` — every level above the key, least specific first:
      organization, project, each team from the top down, the person, and
      the key, each with its own default, whether it is locked, and whether
      that default names a profile that exists.
    * `effective` — exactly what `Ixway.Gateway.RoutingPolicy.default_for/1`
      answers for the key once this projection is installed: the same shape,
      from the same rule.
    * `result` — where a plain model name goes: `{:profile, name}`,
      `{:dangling, name}` when the winning default names no profile (the
      request goes to the model the client asked for), or `:requested_model`
      when no level sets one.
    * `allowed` — whether the key may use the winning profile
      (`Ixway.Gateway.ProfileAccess`); nil when there is none.
    * `steps` — the explanation, one sentence per step, as segments.
  """
  @type explanation :: %{
          key: map(),
          principal: %{id: Ecto.UUID.t(), name: String.t() | nil} | nil,
          levels: [map()],
          effective: {:ok, map()} | :none,
          result: {:profile, String.t()} | {:dangling, String.t()} | :requested_model,
          allowed: boolean() | nil,
          steps: [[segment()]]
        }

  @doc """
  Explains one key's routing default, read from Postgres as the projection
  reads it (ADR-0249 decision 6). `{:error, :not_found}` for no such key.

  The answer is `resolve/4`'s, combined with the key's own default by
  `Ixway.Gateway.RoutingPolicy.default_for/2` — the function the request
  path's lookup goes through — so the explanation and the projected answer
  cannot disagree. A key that is not active is not projected, and its
  explanation says the levels above it do not reach it.
  """
  @spec explain(key_id :: Ecto.UUID.t(), at :: DateTime.t()) ::
          {:ok, explanation()} | {:error, :not_found}
  def explain(key_id, at \\ DateTime.utc_now()) do
    with {:ok, id} <- Ecto.UUID.cast(key_id),
         %Key{} = key <- Repo.get(Key, id) do
      {:ok, explain(key, Org.mapping(project_id: key.project_id), at, levels_for(key.project_id))}
    else
      _invalid_or_missing -> {:error, :not_found}
    end
  end

  @doc "The levels above a project's keys (`t:levels/0`), read from Postgres."
  @spec levels_for(project_id :: Ecto.UUID.t()) :: levels()
  def levels_for(project_id) do
    %{
      project: Repo.get(Project, project_id),
      organization: if(project_id == Project.default_id(), do: :root, else: organization_unit())
    }
  end

  @doc "`explain/2` over loaded rows."
  @spec explain(Key.t(), Mapping.t(), DateTime.t(), levels()) :: explanation()
  def explain(%Key{} = key, %Mapping{} = mapping, %DateTime{} = at, levels) do
    projected = if key.status == "active", do: resolve(key.id, mapping, at, levels), else: :none
    effective = RoutingPolicy.default_for(key, projected)
    principal = principal(key.id, mapping)

    {teams, organization} =
      case principal do
        %Principal{} -> chain(principal, mapping, at, levels[:organization])
        nil -> {[], nil}
      end

    organization = organization || display_organization(mapping, levels[:organization])
    result = result(effective)
    # The key as the gateway enforces it: its project narrows what it may name.
    allowed = allowed(Keys.effective(key, levels[:project]), result)

    %{
      key: %{
        id: key.id,
        name: key.name,
        project_id: key.project_id,
        default_intent: blank_to_nil(key.default_intent),
        status: key.status
      },
      principal: principal && %{id: principal.id, name: principal.display_name},
      levels: explain_levels(key, principal, Enum.reverse(teams), organization, levels[:project]),
      effective: effective,
      result: result,
      allowed: allowed,
      steps: steps(key, principal, effective, result, allowed, mapping, levels)
    }
  end

  @doc "An explanation's step as plain text, for a reader with no page."
  @spec step_text([segment()]) :: String.t()
  def step_text(segments),
    do: Enum.map_join(segments, fn {_kind, text} -> text end)

  # The organization a key with no team still sits under, for display: the
  # explanation shows it even when the descent cannot reach it.
  defp display_organization(mapping, :root) do
    case Enum.filter(Map.values(mapping.units), &is_nil(&1.parent_id)) do
      [root] -> root
      _none_or_several -> nil
    end
  end

  defp display_organization(_mapping, %Unit{} = unit), do: unit
  defp display_organization(_mapping, _none), do: nil

  defp explain_levels(key, principal, teams, organization, project) do
    [
      organization &&
        level(:organization, organization.id, organization.name, organization),
      project &&
        %{
          level: :project,
          id: project.id,
          name: project.name,
          default: blank_to_nil(project.default_intent),
          locked: false,
          active: true
        },
      Enum.map(teams, &level(:team, &1.id, &1.name, &1)),
      principal && level(:person, principal.id, principal.display_name, principal),
      %{
        level: :key,
        id: key.id,
        name: key.name,
        default: blank_to_nil(key.default_intent),
        locked: false,
        active: key.status == "active"
      }
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Map.put(&1, :dangling, dangling?(&1.default)))
  end

  defp level(kind, id, name, row) do
    %{
      level: kind,
      id: id,
      name: name,
      default: blank_to_nil(row.default_intent),
      locked: row.default_intent_override == true and blank_to_nil(row.default_intent) != nil,
      active: row.status == "active"
    }
  end

  @doc "Whether `name` is a default naming no routing profile (ADR-0086 decision 6)."
  @spec dangling?(name :: String.t() | nil) :: boolean()
  def dangling?(nil), do: false
  def dangling?(name), do: Registry.intent(name) == :error

  defp result(:none), do: :requested_model

  defp result({:ok, %{intent: name}}) do
    if dangling?(name), do: {:dangling, name}, else: {:profile, name}
  end

  # The plug's check (`Ixway.Gateway.ProfileAccess.authorize/2`) over the
  # resolution the default produces: the profile, or for a dangling default
  # the client's own model, which a key with an allowlist does not admit.
  defp allowed(_key, :requested_model), do: nil

  defp allowed(key, {:profile, name}),
    do: ProfileAccess.authorize(key, %{intent: %{name: name}}) == :ok

  defp allowed(key, {:dangling, _name}),
    do: ProfileAccess.authorize(key, %{intent: nil}) == :ok

  defp steps(key, principal, effective, result, allowed, mapping, levels) do
    own = blank_to_nil(key.default_intent)

    [
      if(own,
        do: [{:text, "The key's own default is "}, {:profile, own}, {:text, "."}],
        else: [{:text, "The key sets no default of its own."}]
      ),
      key.status != "active" &&
        [{:text, "The key is not active, so no level above it applies."}],
      key.status == "active" && is_nil(principal) &&
        [{:text, "No person is bound to the key, so only its project's default can apply."}],
      winner(effective, own, mapping, levels),
      outcome(result, allowed)
    ]
    |> Enum.filter(&is_list/1)
  end

  defp winner(:none, _own, _mapping, _levels),
    do: [{:text, "No level sets a default."}]

  defp winner({:ok, %{level: :key_default_intent}}, _own, _mapping, _levels),
    do: [{:text, "Nothing above the key is enforced, so its own default wins."}]

  defp winner({:ok, %{level: level, intent: name, policy: policy}}, own, mapping, levels) do
    who = who(level, policy, mapping, levels)

    cond do
      policy.override ->
        [
          {:text, "#{who} sets "},
          {:profile, name},
          {:text,
           " as an enforced default, which beats every default below it" <>
             if(own, do: ", the key's own included.", else: ".")}
        ]

      own ->
        # An unlocked level never beats a key's own default; reaching here
        # would be the plug's rule changing, and the sentence says so.
        [{:text, "#{who}'s default is "}, {:profile, name}, {:text, "."}]

      true ->
        [{:text, "#{who}'s default applies: "}, {:profile, name}, {:text, "."}]
    end
  end

  defp who(:principal_default_intent, policy, mapping, _levels) do
    case Map.get(mapping.principals, policy.principal_id) do
      %Principal{display_name: name} when is_binary(name) -> name
      _missing -> "The key's person"
    end
  end

  defp who(:unit_default_intent, policy, mapping, levels) do
    case Map.get(mapping.units, policy.unit_id) || levels[:organization] do
      %Unit{id: id, name: name} when id == policy.unit_id and is_binary(name) ->
        if organization?(id, mapping, levels),
          do: "The organization (#{name})",
          else: "The #{name} unit"

      _missing ->
        "The organization"
    end
  end

  defp who(:project_default_intent, _policy, _mapping, levels) do
    case levels[:project] do
      %Project{name: name} -> "The #{name} project"
      _none -> "The project"
    end
  end

  defp organization?(unit_id, mapping, levels) do
    case levels[:organization] do
      %Unit{id: ^unit_id} -> true
      :root -> match?(%Unit{parent_id: nil}, Map.get(mapping.units, unit_id))
      _other -> false
    end
  end

  defp outcome(:requested_model, _allowed),
    do: [{:text, "A plain model name goes to the model the client asked for."}]

  defp outcome({:dangling, name}, allowed) do
    [
      {:profile, name},
      {:text,
       " is not a routing profile, so the default does not apply: " <>
         if(allowed,
           do: "the request goes to the model the client asked for.",
           else: "the key allows only named profiles, so the request is refused."
         )}
    ]
  end

  defp outcome({:profile, _name}, true),
    do: [{:text, "The key is allowed to use that profile."}]

  defp outcome({:profile, _name}, false),
    do: [{:text, "The key is not allowed to use that profile, so the request is refused."}]

  defp principal(key_id, mapping) do
    with principal_id when is_binary(principal_id) <-
           Mapping.lookup(mapping, "virtual_key", key_id),
         %Principal{status: "active"} = principal <- Map.get(mapping.principals, principal_id) do
      principal
    else
      _absent_or_retired -> nil
    end
  end

  # The principal's team chain, nearest first, and the organization unit.
  # `:root` takes the chain's own root (parent_id nil) as the organization,
  # so a team chain never contains it; a unit from another tree is the
  # organization only for a principal placed in a team, the way the root
  # always was reached.
  defp chain(principal, mapping, at, organization) do
    units =
      case Org.unit_at(mapping, principal.id, at) do
        %Unit{} = unit -> walk(unit, mapping, map_size(mapping.units), [])
        nil -> []
      end

    case {organization, units} do
      {_any, []} ->
        {[], nil}

      {:root, units} ->
        case List.last(units) do
          %Unit{parent_id: nil} = root -> {Enum.drop(units, -1), root}
          _orphan -> {units, nil}
        end

      {%Unit{} = organization, units} ->
        {units, organization}

      {nil, units} ->
        {units, nil}
    end
  end

  # Up `parent_id`, nearest first. `fuel` starts at the number of units and
  # bounds the walk: `Ixway.Org.update_unit/2` refuses a parent that would
  # close a cycle, so the tree is acyclic by construction, but this runs
  # in a supervised projector and a hand-edited `parent_id` is not worth an
  # unkillable loop.
  defp walk(_unit, _mapping, 0, acc), do: Enum.reverse(acc)

  defp walk(%Unit{} = unit, mapping, fuel, acc) do
    case unit.parent_id && Map.get(mapping.units, unit.parent_id) do
      %Unit{} = parent -> walk(parent, mapping, fuel - 1, [unit | acc])
      _root_or_orphan -> Enum.reverse([unit | acc])
    end
  end

  # ADR-0090 decision 2: among locked defaults the least specific wins, so
  # the walk keeps the *farthest* one — the organization before every team,
  # and a team's department before the team. A team cannot carve itself out
  # of a lock above it by setting its own. A retired unit locks nothing.
  # `units` arrives least specific first.
  defp unit_override(units, principal) do
    units
    |> Enum.reject(&is_nil/1)
    |> Enum.find_value(:none, fn unit ->
      case override_intent(unit) do
        nil -> nil
        intent -> {:ok, entry(intent, :unit, principal.id, unit, true)}
      end
    end)
  end

  defp principal_override(%Principal{default_intent_override: true} = principal) do
    case blank_to_nil(principal.default_intent) do
      nil -> :none
      intent -> {:ok, entry(intent, :principal, principal.id, nil, true)}
    end
  end

  defp principal_override(%Principal{}), do: :none

  defp principal_default(%Principal{} = principal) do
    case blank_to_nil(principal.default_intent) do
      nil -> :none
      intent -> {:ok, entry(intent, :principal, principal.id, nil, false)}
    end
  end

  # Nearest first. A retired unit supplies nothing but does not stop the
  # walk — retiring a team must not silently promote its members to its
  # parent's policy *and* must not strand them without one.
  defp unit_default(teams, principal) do
    Enum.find_value(teams, :none, fn unit ->
      case unit.status == "active" and blank_to_nil(unit.default_intent) do
        intent when is_binary(intent) -> {:ok, entry(intent, :unit, principal.id, unit, false)}
        _silent -> nil
      end
    end)
  end

  defp project_default(%Project{} = project, principal_id) do
    case blank_to_nil(project.default_intent) do
      nil ->
        :none

      intent ->
        {:ok,
         %{
           intent: intent,
           level: :project,
           principal_id: principal_id,
           unit_id: nil,
           unit_path: nil,
           project_id: project.id,
           override: false
         }}
    end
  end

  defp project_default(_no_project, _principal_id), do: :none

  defp organization_default(%Unit{status: "active"} = unit, principal) do
    case blank_to_nil(unit.default_intent) do
      nil -> :none
      intent -> {:ok, entry(intent, :unit, principal.id, unit, false)}
    end
  end

  defp organization_default(_none_or_retired, _principal), do: :none

  defp override_intent(%Unit{status: "active", default_intent_override: true} = unit),
    do: blank_to_nil(unit.default_intent)

  defp override_intent(%Unit{}), do: nil

  defp entry(intent, level, principal_id, unit, override) do
    %{
      intent: intent,
      level: level,
      principal_id: principal_id,
      unit_id: unit && unit.id,
      unit_path: unit && unit.path,
      override: override
    }
  end

  # The key column's semantics, held to at every level: blank reads as nil,
  # because no imposition is the right reading of an empty admin field.
  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
