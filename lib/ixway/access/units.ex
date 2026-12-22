defmodule Ixway.Access.Units do
  @moduledoc """
  Unit grants (ADR-0215): `(user, org_unit)` read grants beside project grants.

  A grant covers the unit and its descendants as the tree stands when a read is
  resolved, so a reorganization moves what a grant covers without rewriting
  grants. Creating, replacing and deleting a grant serializes under the access
  lock, bumps the account's `access_version` and is audited like a project
  grant. A grant lapses at `expires_at`; a lapsed row is ignored at read time.
  A unit grant never confers a Configure capability.
  """
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Accounts.{Scope, UnitGrant, User}
  alias Ixway.Org.Unit
  alias Ixway.Repo

  @doc """
  The given units and every descendant, sorted. Unknown ids are dropped.
  Retired units stay in: history under a retired team is still that team's.
  """
  @spec expand(unit_ids :: [Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def expand([]), do: []

  def expand(unit_ids) do
    rows = Repo.all(from u in Unit, select: {u.id, u.parent_id})
    known = MapSet.new(rows, &elem(&1, 0))
    children = Enum.group_by(rows, &elem(&1, 1), &elem(&1, 0))
    roots = unit_ids |> Enum.filter(&MapSet.member?(known, &1)) |> MapSet.new()

    roots
    |> Enum.reduce(roots, &descend(&1, children, &2))
    |> Enum.sort()
  end

  defp descend(id, children, seen) do
    children
    |> Map.get(id, [])
    |> Enum.reject(&MapSet.member?(seen, &1))
    |> Enum.reduce(seen, fn child, acc -> descend(child, children, MapSet.put(acc, child)) end)
  end

  @doc "Grants of one account, expired ones included, for an organization-wide access manager."
  @spec list(scope :: Scope.t() | nil, user_id :: Ecto.UUID.t()) ::
          {:ok, [struct()]} | {:error, :forbidden}
  def list(scope, user_id) do
    with true <- Access.org_access_manager?(scope),
         {:ok, id} <- Ecto.UUID.cast(user_id) do
      {:ok,
       Repo.all(from g in UnitGrant, where: g.user_id == ^id, order_by: [asc: g.org_unit_id])}
    else
      _ -> {:error, :forbidden}
    end
  end

  @doc """
  Grants the unit (and its descendants) to a unit-capable account, or replaces
  the expiry of an existing grant. Needs organization-level `:access_manage`.
  """
  @spec put_unit_grant(
          scope :: Scope.t() | nil,
          user_id :: Ecto.UUID.t(),
          org_unit_id :: Ecto.UUID.t(),
          attrs :: map()
        ) :: {:ok, struct()} | {:error, term()}
  def put_unit_grant(scope, user_id, org_unit_id, attrs \\ %{}) do
    Access.change(scope, fn ->
      with :ok <- Access.authorize(scope, :access_manage),
           %User{} = user <- fetch(User, user_id),
           %Unit{} = unit <- fetch(Unit, org_unit_id),
           :ok <- grantable(scope, user) do
        persist(scope, user, unit, attrs)
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  defp persist(scope, user, unit, attrs) do
    existing = Repo.get_by(UnitGrant, user_id: user.id, org_unit_id: unit.id)

    changeset =
      UnitGrant.changeset(existing || %UnitGrant{}, %{
        user_id: user.id,
        org_unit_id: unit.id,
        expires_at: Map.get(attrs, :expires_at, Map.get(attrs, "expires_at")),
        granted_by_id: actor_id(scope)
      })

    with {:ok, saved} <- Repo.insert_or_update(changeset) do
      bumped = Access.bump!(user)

      Access.audit!(scope, :unit_grant_put, saved.id, bumped.access_version, %{
        user_id: user.id,
        unit_id: unit.id
      })

      {:ok, saved}
    end
  end

  @doc "Deletes one unit grant under the access lock."
  @spec revoke_unit_grant(scope :: Scope.t() | nil, grant_id :: Ecto.UUID.t()) ::
          {:ok, struct()} | {:error, term()}
  def revoke_unit_grant(scope, grant_id) do
    Access.change(scope, fn ->
      with :ok <- Access.authorize(scope, :access_manage),
           %UnitGrant{} = grant <- fetch(UnitGrant, grant_id),
           %User{} = user <- Repo.get(User, grant.user_id),
           :ok <- not_own_grant(scope, user),
           {:ok, _} <- Repo.delete(grant) do
        bumped = Access.bump!(user)

        Access.audit!(scope, :unit_grant_revoke, grant.id, bumped.access_version, %{
          user_id: user.id,
          unit_id: grant.org_unit_id
        })

        {:ok, grant}
      else
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end

  # Only accounts a unit can scope take a grant, and a security administrator
  # never edits their own reach.
  defp grantable(scope, user) do
    with :ok <- not_own_grant(scope, user),
         true <- user.role in Access.unit_roles() do
      :ok
    else
      false -> {:error, :forbidden}
      error -> error
    end
  end

  defp not_own_grant(scope, user) do
    case Access.refresh(scope) do
      %Scope{actor_type: :human, role: "security_admin", actor_id: id} when id == user.id ->
        {:error, :forbidden}

      _ ->
        :ok
    end
  end

  defp actor_id(scope) do
    case Access.refresh(scope) do
      %Scope{actor_type: :human, actor_id: id} -> id
      _ -> nil
    end
  end

  defp fetch(schema, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(schema, id)
      _ -> nil
    end
  end
end
