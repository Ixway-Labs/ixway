defmodule Ixway.Batches.Visibility do
  @moduledoc """
  Current custody and project boundaries for durable-work metadata.

  My jobs includes personal ownership and service custodianship in projects
  the human can still read. Attribution and issuer identity grant nothing.
  Workload aggregates use aggregate project authority; identifiable rows also
  need people disclosure. Operations retains its organization-wide boundary.
  No browser read loads a batch credential, payload or native configuration.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Execution, Repo}
  alias Ixway.Accounts.Scope
  alias Ixway.Batches.Queue
  alias Ixway.Gateway.Key

  @type audience :: :operations | :mine | :project | :aggregate

  @doc "Lists project identifiers and names available for aggregate workload reporting."
  @spec projects(scope :: struct() | nil) :: [map()]
  def projects(scope) do
    Access.pass(fn ->
      ids = aggregate_projects(scope)

      Repo.all(
        from p in Execution.Project,
          where: p.id in ^ids,
          order_by: p.name,
          select: %{id: p.id, name: p.name}
      )
    end)
  end

  @doc "Durable submissions have no trusted unit attribution; unit-only reports stay closed."
  @spec unit_limited?(scope :: struct() | nil) :: boolean()
  def unit_limited?(scope), do: match?({:units, _}, Access.read_population(scope))

  defp aggregate_projects(scope),
    do: if(unit_limited?(scope), do: [], else: Access.projects(scope, :aggregate_read))

  @doc "Builds the key query for an audience using current custody and disclosure permissions."
  @spec keys(scope :: struct() | nil, audience :: audience()) :: Ecto.Query.t()
  def keys(scope, audience) do
    Access.pass(fn -> key_query(Access.current(scope), audience) end)
  end

  defp key_query(%Scope{actor_type: :human, actor_id: id} = scope, :mine) do
    projects = Access.projects(scope, :query_read)

    from k in Key,
      where: k.project_id in ^projects,
      where:
        (k.custody_kind == "personal" and k.owner_user_id == ^id) or
          (k.custody_kind == "service" and k.service_custodian_user_id == ^id)
  end

  defp key_query(scope, audience) when audience in [:project, :aggregate] do
    projects = aggregate_projects(scope)

    projects =
      Enum.filter(projects, fn id ->
        Access.allowed?(scope, :query_read, id) and
          (audience == :aggregate or Access.allowed?(scope, :people_read, id))
      end)

    from k in Key, where: k.project_id in ^projects
  end

  # ADR-0253: this org-wide population already covers disabled projects.
  # Their known remote work and retained outcomes still need operator custody.
  defp key_query(scope, :operations) do
    if Queue.readable?(scope), do: from(k in Key), else: from(k in Key, where: false)
  end

  defp key_query(_, _), do: from(k in Key, where: false)

  @doc "Why this reader cannot change this submission, independent of the displayed controls."
  @spec control(scope :: struct() | nil, key_id :: String.t(), audience :: audience()) ::
          :ok | :read_only | :permission | :authentication
  def control(scope, key_id, audience) do
    Access.pass(fn ->
      current = Access.current(scope)

      key =
        Repo.one(
          from k in keys(current, audience),
            where: k.id == ^key_id,
            select: %{id: k.id, project_id: k.project_id}
        )

      cond do
        not Commands.writable?() -> :read_only
        is_nil(key) -> :permission
        not capability?(current, key, audience) -> :permission
        not (current.actor_type == :system or Access.assured?(current)) -> :authentication
        true -> :ok
      end
    end)
  end

  defp capability?(scope, _key, :operations),
    do: MapSet.member?(scope.permissions, :operator_manage)

  defp capability?(_scope, _key, :mine), do: true

  defp capability?(scope, key, :project),
    do: Access.permitted_for?(scope, :project_configure, key.project_id)

  defp capability?(_, _, _), do: false

  @doc "Results stay in the viewer's verified custody and require content disclosure."
  @spec result_readable?(scope :: struct() | nil, key_id :: String.t()) :: boolean()
  def result_readable?(scope, key_id) do
    Access.pass(fn ->
      current = Access.current(scope)

      case Repo.one(
             from k in keys(current, :mine),
               where: k.id == ^key_id,
               select: %{project_id: k.project_id}
           ) do
        nil ->
          false

        key ->
          current.role != "finance" and
            (current.self_content == true or
               Access.allowed?(current, :content_read, key.project_id))
      end
    end)
  end
end
