defmodule Ixway.Admin.Operations.RoutingPolicyDefault do
  @moduledoc """
  Set or clear the default routing profile of the organization, a project,
  a team or a person, and whether it is enforced on everyone below.

  Tier 2 ("change routing order, strategy, fallback targets or policy
  defaults"). See `Ixway.Admin.Operation`.

  ## Arguments

  `level` is `organization`, `project`, `team` (also `unit`) or `person`
  (also `principal`). The row is named by `id`, or by `name`: a project's
  slug or name, a team's name, a person's display name; a name more than one
  row carries is refused, and the harness passes the id instead. The
  organization needs neither. `profile` is the profile name, or null to
  inherit. `locked` enforces the default on everyone below, keys' own
  defaults included; a project default cannot be enforced, and clearing a
  default clears its lock.

  ## Checks, fence and write

  The profile must be one the level's keys could use: an organization
  profile, including one a `routing.profile.put` earlier in the same plan
  creates (`describe/3`), or a profile the row's own project built. The
  description says who inherits it under the descent
  (`docs/configure/routing-policy.md`) and counts the active keys beneath the
  level and those taking their default from it now
  (`Ixway.Org.RoutingPolicy.Tree`).

  Two rows may not exist yet. On a fresh install the default project has no
  team tree, so there is no organization root (`Ixway.Operator.RoutingChanges.organization/0`);
  the description says the change creates one, fenced as
  `%{"organization" => "absent"}`, and apply creates it through
  `Ixway.Operator.RoutingChanges.create_organization/1` before setting its
  default. A tree with several roots has no organization and is refused. A
  project named by a `project.create` earlier in the same plan is described
  as that new project (`Ixway.Admin.Operations.PlannedProject`), fenced as
  `%{"created_in_plan" => slug}`; apply sets the default only on the project
  this plan created.

  Otherwise the fence is the row's id with its default and lock as described. The
  write is `Ixway.Operator.RoutingChanges.set_policy_default/6`, the Routing
  policy page's own path: it re-checks `configure_gateway` with assurance,
  locks the row, refuses a changed default, and writes through the org
  model's checked functions (which authorize `project_configure` and log the
  change).
  """
  @behaviour Ixway.Admin.Operation

  import Ecto.Query

  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.PlannedProject
  alias Ixway.Execution.Project
  alias Ixway.Operator.RoutingChanges
  alias Ixway.Org.{Principal, Unit}
  alias Ixway.Repo

  @fields ~w(level id name profile locked)
  @levels %{
    "organization" => "organization",
    "project" => "project",
    "team" => "team",
    "unit" => "team",
    "person" => "person",
    "principal" => "person"
  }

  @impl true
  def kind, do: "routing.policy.default"

  @impl true
  def tier, do: 2

  @impl true
  def summary,
    do:
      "Set (or clear with null) the default routing profile of the organization, a project, " <>
        "a unit or a person: {\"level\", \"id\" or \"name\", \"profile\", \"locked\"}."

  @impl true
  def input_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["level", "profile"],
      "properties" => %{
        "level" => %{
          "type" => "string",
          "enum" => Map.keys(@levels) |> Enum.sort(),
          "description" =>
            "Where the default is set. unit (also accepted as team) is a unit of the organization tree; principal is a person."
        },
        "id" => %{"type" => "string", "description" => "The row's id. Not for organization."},
        "name" => %{
          "type" => "string",
          "description" => "A project's slug or name, a unit's name or a person's display name."
        },
        "profile" => %{
          "oneOf" => [%{"type" => "string"}, %{"type" => "null"}],
          "description" => "The routing profile's name, or null to inherit."
        },
        "locked" => %{
          "type" => "boolean",
          "description" =>
            "Enforce it on everyone below, keys' own defaults included. Not for a project."
        }
      }
    }
  end

  # ── cast ──

  @impl true
  def cast(args) when is_map(args) do
    with :ok <- known_fields(args),
         {:ok, level} <- level(args["level"]),
         {:ok, row} <- row(level, args),
         {:ok, profile} <- profile(args),
         {:ok, locked} <- locked(level, args["locked"]) do
      {:ok,
       %{"level" => level, "profile" => profile, "locked" => locked}
       |> Map.merge(row)
       |> project_id(level)}
    end
  end

  def cast(_args), do: {:error, "Pass level, the row and profile as an object."}

  defp known_fields(args) do
    case Map.keys(args) -- @fields do
      [] -> :ok
      unknown -> {:error, "Unknown field: #{unknown |> Enum.sort() |> Enum.join(", ")}."}
    end
  end

  defp level(level) do
    case Map.fetch(@levels, level) do
      {:ok, level} -> {:ok, level}
      :error -> {:error, "Give level as organization, project, team or person."}
    end
  end

  defp row("organization", args) do
    if Map.has_key?(args, "id") or Map.has_key?(args, "name"),
      do: {:error, "The organization is named by its level alone; pass no id or name."},
      else: {:ok, %{}}
  end

  defp row(_level, %{"id" => _, "name" => _}), do: {:error, "Pass id or name, not both."}

  defp row(_level, %{"id" => id}) when is_binary(id) do
    case uuid(id) do
      {:ok, id} -> {:ok, %{"id" => id}}
      :error -> {:error, "\"id\" is not a row id."}
    end
  end

  defp row(_level, %{"name" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> {:error, "Name the row by id or name."}
      name -> {:ok, %{"name" => name}}
    end
  end

  defp row(level, _args), do: {:error, "Name the #{level} by id or name."}

  defp profile(%{"profile" => nil}), do: {:ok, nil}

  defp profile(%{"profile" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> {:error, "Name a routing profile, or pass null to inherit."}
      name -> {:ok, name}
    end
  end

  defp profile(_args), do: {:error, "Pass profile: a routing profile's name, or null to inherit."}

  defp locked(_level, nil), do: {:ok, false}
  defp locked(_level, false), do: {:ok, false}
  defp locked("project", true), do: {:error, "A project default cannot be enforced."}
  defp locked(_level, true), do: {:ok, true}
  defp locked(_level, _value), do: {:error, "Give locked as true or false."}

  # A project named by id is the project the token's scope must cover.
  defp project_id(%{"id" => id} = params, "project"), do: Map.put(params, "project_id", id)
  defp project_id(params, _level), do: params

  # Only the 36-character text form: `Ecto.UUID.cast/1` also takes any
  # 16-byte binary, which a name can be.
  defp uuid(text) when byte_size(text) == 36, do: Ecto.UUID.cast(text)
  defp uuid(_text), do: :error

  # ── permitted?, describe ──

  @impl true
  def may_plan?(scope), do: permitted?(scope, %{})

  @impl true
  def permitted?(scope, _params), do: RoutingChanges.policy_permitted?(scope)

  @impl true
  def describe(scope, params), do: describe(scope, params, [])

  @impl true
  def describe(scope, %{"level" => level, "profile" => profile} = params, prior) do
    document = Operations.planned_topology(prior)

    case resolve(scope, params, prior) do
      {:ok, row} -> describe_row(level, row, profile, params, document)
      {:planned, target} -> describe_planned(level, target, profile, params, document)
      {:error, message} -> {:error, message}
    end
  end

  defp describe_row(level, row, profile, params, document) do
    before = RoutingChanges.policy_state(level, row)
    locked = RoutingChanges.effective_lock(level, profile, params["locked"])

    with :ok <- changed(before, profile, locked),
         :ok <-
           RoutingChanges.profile_usable(
             profile,
             RoutingChanges.policy_project(level, row),
             document
           ),
         :ok <- allowed_for_keys(row, profile) do
      name = RoutingChanges.policy_name(level, row)
      review = review(level, name, profile, locked, before)

      {:ok,
       %{
         label: review.label,
         target: "#{RoutingChanges.level_label(level)} #{name}",
         before: review.before,
         after: review.after,
         consequences: review.consequences ++ [RoutingChanges.policy_reach(level, row.id)],
         fence: %{"id" => row.id, "default" => before.default, "locked" => before.locked},
         egress: []
       }}
    end
  end

  # A row that does not exist yet: the organization root a fresh install
  # lacks, which apply creates, or a project that a `project.create` earlier
  # in the plan creates. Either starts with no default and no lock.
  defp describe_planned(level, target, profile, params, document) do
    before = %{default: nil, locked: false}
    locked = RoutingChanges.effective_lock(level, profile, params["locked"])
    {name, project_id, created, reach, fence} = planned_row(target)

    with :ok <- changed(before, profile, locked),
         :ok <- RoutingChanges.profile_usable(profile, project_id, document) do
      review = review(level, name, profile, locked, before)

      {:ok,
       %{
         label: review.label,
         target: "#{RoutingChanges.level_label(level)} #{name}",
         before: review.before,
         after: review.after,
         consequences: [created | review.consequences] ++ [reach],
         fence: Map.merge(fence, %{"default" => nil, "locked" => false}),
         egress: []
       }}
    end
  end

  defp planned_row(:organization),
    do:
      {RoutingChanges.organization_root_name(), Project.default_id(),
       RoutingChanges.organization_creation(), "Active keys beneath it: 0.",
       %{"organization" => "absent"}}

  # A project's own profiles cannot exist before the project does, so only
  # an organization profile is usable (owner nil).
  defp planned_row(%Project{} = project),
    do:
      {project.name, nil,
       "Project #{project.name} (#{project.slug}) is created earlier in this plan; the " <>
         "default is set on it once it exists.",
       "Active keys beneath it: 0; keys created in it later take this default unless their " <>
         "key, person or unit sets a nearer one.", PlannedProject.fence(project)}

  defp review(level, name, profile, locked, before),
    do:
      RoutingChanges.policy_review(%{
        level: level,
        name: name,
        default: profile,
        locked: locked,
        before: before
      })

  defp changed(%{default: profile, locked: locked}, profile, locked),
    do: {:error, "That default is already set."}

  defp changed(_before, _profile, _locked), do: :ok

  # A project's keys may be restricted to a list of profiles; a default
  # outside it is refused (`Ixway.Execution.update_project_default/4`).
  defp allowed_for_keys(%Project{credential_allowed_intents: [_ | _] = allowed}, name)
       when is_binary(name) do
    if name in allowed, do: :ok, else: {:error, "The project's keys may not use #{name}."}
  end

  defp allowed_for_keys(_row, _name), do: :ok

  # A fresh install's default project has no team tree, so it has no
  # organization root yet: the change creates one (`describe_planned/5`).
  defp resolve(_scope, %{"level" => "organization"}, _prior) do
    case RoutingChanges.organization() do
      {:ok, unit} ->
        {:ok, unit}

      :absent ->
        {:planned, :organization}

      :forest ->
        {:error,
         "The default project's unit tree has several roots, so no unit is the " <>
           "organization; set the default on each root unit instead."}
    end
  end

  defp resolve(_scope, %{"level" => level, "id" => id}, _prior) do
    case RoutingChanges.policy_row(level, id) do
      {:ok, row} -> {:ok, row}
      {:error, :not_found} -> {:error, "There is no #{level} #{id}."}
    end
  end

  defp resolve(scope, %{"level" => level, "name" => name}, prior) do
    case named(level, name) do
      [row] -> RoutingChanges.policy_row(level, row.id) |> found(level, name)
      [] -> planned_project(scope, level, name, prior)
      _several -> {:error, "Several #{level} rows are named #{name}; pass its id."}
    end
  end

  defp planned_project(scope, "project", name, prior) do
    case PlannedProject.planned(prior, name, true) do
      %Project{} = project ->
        if PlannedProject.authorized?(scope),
          do: {:planned, project},
          else: {:error, "You may not set a default on a project this plan creates."}

      nil ->
        {:error, "There is no project named #{name}."}
    end
  end

  defp planned_project(_scope, level, name, _prior),
    do: {:error, "There is no #{level} named #{name}."}

  defp found({:ok, row}, _level, _name), do: {:ok, row}
  defp found(_missing, level, name), do: {:error, "There is no #{level} named #{name}."}

  defp named("project", name) do
    case Repo.all(from p in Project, where: p.slug == ^name and p.status == "active") do
      [] -> Repo.all(from p in Project, where: p.name == ^name and p.status == "active")
      by_slug -> by_slug
    end
  end

  defp named("team", name),
    do: Repo.all(from u in Unit, where: u.name == ^name and u.status == "active")

  defp named("person", name),
    do: Repo.all(from p in Principal, where: p.display_name == ^name and p.status == "active")

  # ── apply ──

  # The organization root a fresh install lacked: created first, through
  # the checked writer, then its default set against the empty state the
  # plan described.
  @impl true
  def apply(scope, %{"level" => "organization"} = params, %{"organization" => "absent"} = fence) do
    case RoutingChanges.create_organization(scope) do
      {:ok, unit} -> set_default(scope, params, unit.id, fence)
      {:error, reason} -> refused(reason)
    end
  end

  # A project an earlier `project.create` of this plan has just created.
  def apply(scope, %{"level" => "project"} = params, %{"created_in_plan" => slug} = fence) do
    project = Repo.get_by(Project, slug: slug, status: "active") || %Project{}

    with :ok <- PlannedProject.check(project, fence),
         do: set_default(scope, params, project.id, fence)
  end

  def apply(scope, params, %{"id" => id} = fence), do: set_default(scope, params, id, fence)

  def apply(_scope, _params, _fence), do: {:error, :stale}

  # `fence` holds the default and lock as described (string keys), which
  # the writer compares with the row before writing.
  defp set_default(scope, %{"level" => level, "profile" => profile} = params, id, fence) do
    case RoutingChanges.set_policy_default(scope, level, id, profile, fence,
           locked: params["locked"] == true
         ) do
      {:ok, row} ->
        {:ok,
         %{
           summary:
             "#{RoutingChanges.level_label(level)} #{RoutingChanges.policy_name(level, row)} " <>
               if(profile, do: "now defaults to #{profile}.", else: "now inherits its default.")
         }}

      {:error, reason} ->
        refused(reason)
    end
  end

  defp refused(reason) when reason in [:forbidden, :stale_version, :not_found],
    do: {:error, reason}

  defp refused(reason), do: {:error, RoutingChanges.refusal(reason)}
end
