defmodule Ixway.Workspace do
  @moduledoc "Scoped account workspace. Attribution never proves personal resource ownership."
  import Ecto.Query
  alias Ixway.{Access, Execution, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Observe.{Ledger, RequestRecord}

  @doc "Lists the projects this account can query."
  @spec projects(scope :: Scope.t()) :: [Ixway.Execution.Project.t()]
  def projects(%Scope{} = scope) do
    ids = Access.projects(scope, :query_read)
    Enum.filter(Execution.list_projects(), &(&1.id in ids))
  end

  @doc "Limits visible credentials to a project where this account can issue keys."
  @spec keys(scope :: Scope.t(), project_id :: Ecto.UUID.t()) :: [Key.t()]
  def keys(%Scope{} = scope, project_id) do
    if Access.allowed?(scope, :credential_issue, project_id),
      do: Keys.list_keys(scope) |> Enum.filter(&(&1.project_id == project_id)),
      else: []
  end

  @doc "Fetches a visible request after checking key custody and current project access."
  @spec request(scope :: Scope.t(), id :: term()) :: RequestRecord.t() | nil
  def request(%Scope{} = scope, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Scope{} = current <- Access.current(scope),
         %RequestRecord{} = result <- visible_request(current, id),
         true <- current_request?(current, result) do
      result
    else
      _ -> nil
    end
  end

  defp visible_request(scope, id) do
    ids = Access.projects(scope, :query_read)

    from(r in RequestRecord,
      join: k in Key,
      on: k.id == r.virtual_key_id,
      where: r.id == ^id and r.project_id in ^ids,
      select: {r, k.owner_user_id, k.custody_kind}
    )
    |> Repo.one()
    |> disclosed_request(scope)
  end

  defp disclosed_request({r, owner, "personal"}, %{actor_id: owner} = scope),
    do: if(Access.allowed?(scope, :self_read, r.project_id), do: r)

  defp disclosed_request({r, _, _}, scope),
    do: if(Access.allowed?(scope, :people_read, r.project_id), do: r)

  defp disclosed_request(_row, _scope), do: nil

  defp current_request?(scope, request),
    do:
      Access.revision(scope) == scope.access_version and
        Access.allowed?(scope, :query_read, request.project_id)

  @doc "Checks content authority and audits access before delivering a retained request capture."
  @spec capture(scope :: Scope.t(), request_id :: term()) :: Ixway.Observe.RawCapture.t() | nil
  def capture(%Scope{} = scope, request_id) do
    case request(scope, request_id) do
      nil ->
        nil

      r ->
        read_capture(scope, r)
    end
  end

  defp read_capture(scope, r) do
    with %Scope{} = caller <- Access.current(scope),
         true <-
           Access.allowed?(caller, :content_read, r.project_id) or personal_content?(caller, r) do
      deliver_capture(scope, caller, r)
    else
      _ -> deny_capture(scope, r)
    end
  end

  defp personal_content?(%{self_content: true} = caller, r),
    do:
      Repo.exists?(
        from k in Key,
          where:
            k.id == ^r.virtual_key_id and k.owner_user_id == ^caller.actor_id and
              k.custody_kind == "personal"
      )

  defp personal_content?(_caller, _r), do: false

  defp deliver_capture(scope, caller, r) do
    capture = Ledger.capture(r.id)

    if request(scope, r.id) && Access.revision(scope) == caller.access_version do
      Access.audit(scope, :content_read, r.id, :allowed, %{project_id: r.project_id})
      capture
    else
      deny_capture(scope, r)
    end
  end

  defp deny_capture(scope, r) do
    Access.audit(scope, :content_read, r.id, :denied, %{project_id: r.project_id})
    nil
  end
end
