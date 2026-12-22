defmodule Ixway.Efficiency.Scope do
  @moduledoc """
  Current occurrence authority for efficiency reads and detection (ADR-0201).

  A finding belongs to one immutable credential custody boundary. Reporting
  identities and content digests never grant access. Aggregate-only readers
  cannot inspect individual findings. Every reader refreshes both authority
  and disclosure policy, and rechecks them before delivery.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Query.{ReadPolicy, Scope}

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

  @doc "Checks current project membership and permission to inspect individual occurrences."
  @spec allowed?(scope :: Scope.t(), project_id :: String.t()) :: boolean()
  def allowed?(%Scope{} = supplied, project_id) do
    scope = Scope.refresh(supplied) |> Scope.restrict([project_id])
    policy = scope.read_policy || ReadPolicy.current()

    Ecto.UUID.cast(project_id) != :error and project_id in scope.projects and
      policy["query.enabled"] and
      policy["insights.individual_level"] and policy["insights.min_group_size"] == 1 and
      (scope.system or scope.people or project_id in scope.self_projects)
  end

  @doc "Limits project requests to the allowed window and credential custody boundaries."
  @spec requests(scope :: Scope.t(), project_id :: String.t()) :: Ecto.Query.t()
  def requests(%Scope{} = supplied, project_id) do
    scope = Scope.refresh(supplied) |> Scope.restrict([project_id])
    policy = scope.read_policy || ReadPolicy.current()
    since = DateTime.add(DateTime.utc_now(), -policy["query.max_window_days"], :day)

    query = base_requests(project_id, since)

    cond do
      not allowed?(scope, project_id) ->
        where(query, false)

      scope.system or project_id in scope.aggregate_projects ->
        query

      true ->
        where(
          query,
          [custody_key: k],
          k.custody_kind == "personal" and k.owner_user_id == type(^scope.self_owner, :binary_id)
        )
    end
  end

  defp base_requests(project_id, since) do
    from r in RequestRecord,
      as: :request,
      join: k in "virtual_keys",
      as: :custody_key,
      on: k.id == r.virtual_key_id and k.project_id == r.project_id,
      join: p in "projects",
      on: p.id == r.project_id and p.status == "active",
      where: r.project_id == ^project_id and r.requested_at >= ^since,
      where: k.custody_kind in ["personal", "service", "system"]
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
    fresh = Scope.refresh(scope) |> Scope.restrict([project_id])

    allowed?(fresh, project_id) and
      Repo.exists?(
        from k in "virtual_keys",
          where:
            k.id == type(^key_id, :binary_id) and k.project_id == type(^project_id, :binary_id),
          where: k.custody_kind in ["personal", "service", "system"],
          where:
            ^(project_id in fresh.aggregate_projects) or
              (k.custody_kind == "personal" and
                 k.owner_user_id in type(^List.wrap(fresh.self_owner), {:array, :binary_id}))
      )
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
         ) or
         Repo.exists?(
           from k in "virtual_keys",
             where: k.id == type(^key_id, :binary_id) and k.custody_kind == "personal",
             where: k.owner_user_id in type(^List.wrap(current.actor_id), {:array, :binary_id})
         ))
  end
end
