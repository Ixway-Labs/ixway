defmodule Ixway.Efficiency.Scope do
  @moduledoc """
  What the current reader may see of the stored findings (ADR-0305).

  Detection runs for the organization under `Ixway.Efficiency.Detection`. This
  module decides display only, and it is the single place that does: every list,
  detail, evidence, prompt and accounting read starts from `visible_keys/2` or
  `requests/2`.

  A finding belongs to one credential's custody. `reach/2` names the three
  custodies a reader can be admitted to in a project:

    * **own** - personal keys the reader owns. The `insights.*` settings protect
      people from each other, so they do not hide a person's own findings.
    * **shared** - service and system keys. They name no person. Organization-wide
      readers see them under every insight setting.
    * **people** - other people's personal keys. This needs aggregate and people
      access, individual-level insight and a minimum group size of one.

  Nothing is visible while the query plane or detection is off, and keys and
  projects in privacy mode are never shown. Reporting identities and content
  digests grant no access. Every reader refreshes authority and disclosure
  policy, and rechecks both before delivery.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.Scope, as: AccountScope
  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{ReadPolicy, Scope}

  @typedoc "The custodies a reader is admitted to in one project."
  @type reach :: %{owner: Ecto.UUID.t() | nil, shared: boolean(), people: boolean()}

  @none %{owner: nil, shared: false, people: false}

  @doc "Derives the current reader scope, optionally restricted to selected projects."
  @spec for_caller(caller :: term(), project_id :: String.t() | [String.t()] | nil) :: Scope.t()
  def for_caller(caller, project_id \\ nil) do
    scope = Scope.for_caller(Access.current(caller))

    if project_id do
      ids = for raw <- List.wrap(project_id), {:ok, id} <- [Ecto.UUID.cast(raw)], do: id
      Scope.restrict(scope, ids)
    else
      scope
    end
  end

  @doc "The custodies the reader may currently see in a project."
  @spec reach(scope :: Scope.t(), project_id :: String.t()) :: reach()
  def reach(%Scope{} = supplied, project_id) do
    supplied |> reaches([project_id]) |> Map.get(project_id, @none)
  end

  # One refresh and one authority pass for the whole project list.
  defp reaches(supplied, project_ids) do
    Access.pass(fn ->
      scope = Scope.refresh(supplied)
      policy = scope.read_policy || ReadPolicy.current()

      if open?(scope, policy), do: open_reaches(scope, policy, project_ids), else: %{}
    end)
  end

  defp open_reaches(scope, policy, project_ids) do
    organization = Access.read_population(scope.caller) == :org

    for id <- project_ids,
        id in scope.projects,
        into: %{},
        do: {id, project_reach(scope, policy, organization, id)}
  end

  defp open?(%Scope{caller: nil}, _policy), do: false

  defp open?(%Scope{projects: projects}, policy) when is_list(projects),
    do: policy["query.enabled"] and policy["efficiency.detection"] != "off"

  defp open?(_scope, _policy), do: false

  defp project_reach(scope, policy, organization, id) do
    aggregate = id in scope.aggregate_projects

    people =
      aggregate and policy["insights.individual_level"] and
        policy["insights.min_group_size"] == 1 and
        Access.allowed?(scope.caller, :people_read, id)

    %{
      owner: owner(scope.caller),
      shared: people or (aggregate and organization),
      people: people
    }
  end

  defp owner(%AccountScope{actor_type: :human, actor_id: id}) when is_binary(id), do: id
  defp owner(_caller), do: nil

  @doc "Checks whether any finding custody in the project is open to the reader."
  @spec allowed?(scope :: Scope.t(), project_id :: String.t()) :: boolean()
  def allowed?(%Scope{} = scope, project_id), do: reach(scope, project_id) != @none

  @doc "Checks whether the reader may see every person's findings in the project."
  @spec people?(scope :: Scope.t(), project_id :: String.t()) :: boolean()
  def people?(%Scope{} = scope, project_id), do: reach(scope, project_id).people

  @doc """
  The credentials whose findings the reader may see in the given projects, with
  their project, custody kind and owner. This is the custody filter behind every
  other read in this module.
  """
  @spec visible_keys(scope :: Scope.t(), project_ids :: [String.t()]) :: Ecto.Query.t()
  def visible_keys(%Scope{} = scope, project_ids) do
    reaches = reaches(scope, Enum.uniq(project_ids))
    own = admitting(reaches, & &1.owner)
    shared = admitting(reaches, & &1.shared)
    people = admitting(reaches, & &1.people)
    owners = reaches |> Map.values() |> Enum.map(& &1.owner) |> Enum.uniq() |> List.delete(nil)

    from k in "virtual_keys",
      join: p in "projects",
      on: p.id == k.project_id and p.status == "active" and not p.privacy_mode,
      where: not k.privacy_mode,
      where:
        (k.custody_kind == "personal" and k.project_id in type(^people, {:array, :binary_id})) or
          (k.custody_kind in ["service", "system"] and
             k.project_id in type(^shared, {:array, :binary_id})) or
          (k.custody_kind == "personal" and k.project_id in type(^own, {:array, :binary_id}) and
             k.owner_user_id in type(^owners, {:array, :binary_id})),
      select: %{
        id: k.id,
        project_id: k.project_id,
        custody_kind: k.custody_kind,
        owner_user_id: k.owner_user_id
      }
  end

  defp admitting(reaches, custody),
    do: for({id, reach} <- reaches, custody.(reach), do: id)

  @doc "Limits project requests to the allowed window and visible credentials."
  @spec requests(scope :: Scope.t(), project_id :: String.t()) :: Ecto.Query.t()
  def requests(%Scope{} = scope, project_id) do
    policy = Scope.refresh(scope).read_policy || ReadPolicy.current()
    since = DateTime.add(DateTime.utc_now(), -policy["query.max_window_days"], :day)

    from r in RequestRecord,
      as: :request,
      join: k in subquery(visible_keys(scope, [project_id])),
      as: :custody_key,
      on: k.id == r.virtual_key_id and k.project_id == r.project_id,
      where: r.project_id == ^project_id and r.requested_at >= ^since
  end

  @doc "Checks both content authority and the current prose and narrative policies."
  @spec content?(scope :: Scope.t()) :: boolean()
  def content?(%Scope{} = scope) do
    fresh = Scope.refresh(scope)
    policy = fresh.read_policy || ReadPolicy.current()
    fresh.content and policy["query.prose_visible"] and policy["insights.individual_narratives"]
  end

  @doc "Checks whether the credential belongs to the project and falls within the reader's custody scope."
  @spec key_visible?(scope :: Scope.t(), project_id :: String.t(), key_id :: String.t()) ::
          boolean()
  def key_visible?(scope, project_id, key_id) do
    Repo.exists?(
      from k in subquery(visible_keys(scope, [project_id])),
        where: k.id == type(^key_id, :binary_id)
    )
  end

  @doc "Whether the credential is a personal key held by this account. This is custody, not authority."
  @spec own_key?(caller :: AccountScope.t() | nil, key_id :: String.t()) :: boolean()
  def own_key?(caller, key_id) do
    case owner(caller) do
      nil ->
        false

      owner ->
        Repo.exists?(
          from k in "virtual_keys",
            where: k.id == type(^key_id, :binary_id) and k.custody_kind == "personal",
            where: k.owner_user_id == type(^owner, :binary_id)
        )
    end
  end

  @doc "Checks key visibility and the caller's authority to review its findings."
  @spec reviewer?(caller :: term(), project_id :: String.t(), key_id :: String.t()) :: boolean()
  def reviewer?(caller, project_id, key_id) do
    current = Access.current(caller)
    scope = for_caller(current, project_id)

    key_visible?(scope, project_id, key_id) and
      (current.role in ["owner", "operator"] or
         Enum.any?(
           current.project_grants,
           &(&1.project_id == project_id and &1.role == "project_admin")
         ) or own_key?(current, key_id))
  end
end
