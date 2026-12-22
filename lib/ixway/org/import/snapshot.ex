defmodule Ixway.Org.Import.Snapshot do
  @moduledoc """
  The slice of one project's organization an import plan diffs against
  (ADR-0275): its units by path, its principals, each principal's open
  primary placement, its active `asserted_user` claims, and the accounts an
  email can match or link.

  Reads only. The caller checks authority first; `Ixway.Org.Import` does.
  """

  import Ecto.Query

  alias Ixway.Accounts.User
  alias Ixway.Org.{Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Repo

  @type t :: %{
          project_id: Ecto.UUID.t(),
          units: %{String.t() => map()},
          principals: %{Ecto.UUID.t() => map()},
          placements: %{Ecto.UUID.t() => map()},
          handles: %{String.t() => [Ecto.UUID.t()]},
          accounts: %{String.t() => [map()]},
          linked_accounts: MapSet.t()
        }

  @doc """
  Reads the snapshot for `project_id`. Accounts are read only for `emails`,
  the addresses the document names, compared case-insensitively.
  """
  @spec load(project_id :: Ecto.UUID.t(), emails :: [String.t()]) :: t()
  def load(project_id, emails) do
    emails = emails |> Enum.map(&String.downcase/1) |> Enum.uniq()

    units =
      Repo.all(
        from u in Unit,
          where: u.project_id == ^project_id,
          select: map(u, [:id, :path, :name, :kind, :status, :roster_complete])
      )

    principals =
      Repo.all(
        from p in Principal,
          where: p.project_id == ^project_id,
          select: map(p, [:id, :kind, :display_name, :external_ref, :status, :user_id])
      )

    placements =
      Repo.all(
        from m in Membership,
          join: u in Unit,
          on: u.id == m.org_unit_id,
          where: m.project_id == ^project_id and m.primary and is_nil(m.valid_until),
          select: {m.principal_id, %{unit_id: u.id, path: u.path, valid_from: m.valid_from}}
      )

    handles =
      Repo.all(
        from i in PrincipalIdentity,
          where: i.project_id == ^project_id and i.kind == "asserted_user",
          where: is_nil(i.valid_until),
          distinct: true,
          select: {i.value, i.principal_id}
      )

    accounts =
      Repo.all(
        from u in User,
          where: fragment("lower(?::text)", u.email) in ^emails,
          select: %{id: u.id, email: u.email, status: u.status}
      )

    linked =
      Repo.all(
        from p in Principal,
          where: p.user_id in ^Enum.map(accounts, & &1.id),
          select: p.user_id
      )

    %{
      project_id: project_id,
      units: Map.new(units, &{&1.path, &1}),
      principals: Map.new(principals, &{&1.id, &1}),
      placements: Map.new(placements),
      handles: Enum.group_by(handles, &elem(&1, 0), &elem(&1, 1)),
      accounts: Enum.group_by(accounts, &String.downcase(&1.email)),
      linked_accounts: MapSet.new(linked)
    }
  end
end
