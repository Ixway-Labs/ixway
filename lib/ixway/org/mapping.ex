defmodule Ixway.Org.Mapping do
  @moduledoc """
  Everything one read needs to turn a ledger identity into a principal and a
  principal into a unit — loaded once per read, never per row.

  Hundreds of rows at enterprise scale, not millions: identities and
  memberships grow with the roster, not with traffic. `Ixway.Org.mapping/0`
  builds a project directory; `Ixway.Org.global_mapping/0` keeps separate
  directories per project for trusted deployment-wide reporting.
  `Ixway.Org.resolve/2` and `Ixway.Org.unit_at/3` read them.

  Identity bindings are the *currently valid* ones on purpose. Correcting a
  wrong claim is meant to re-attribute history — that is the point of
  resolving at read time instead of writing a principal onto a rollup row.
  Memberships are all of them, closed ones included, because a person who
  moved teams keeps their old spend in the old team.
  """

  alias Ixway.Org.{Membership, Principal, PrincipalIdentity, Unit}

  @type t :: %__MODULE__{
          identities: %{{Ecto.UUID.t() | nil, String.t(), String.t()} => Ecto.UUID.t()},
          principals: %{Ecto.UUID.t() => Principal.t()},
          memberships: %{Ecto.UUID.t() => [Membership.t()]},
          units: %{Ecto.UUID.t() => Unit.t()}
        }

  defstruct identities: %{},
            principals: %{},
            memberships: %{},
            units: %{},
            project_id: nil,
            key_ids: nil,
            key_projects: %{},
            project_mappings: nil

  @doc "Builds a mapping from loaded rows."
  @spec new(
          identities :: [PrincipalIdentity.t()],
          principals :: [Principal.t()],
          memberships :: [Membership.t()],
          units :: [Unit.t()]
        ) :: t()
  def new(identities, principals, memberships, units) do
    %__MODULE__{
      identities: Map.new(identities, &{{&1.source_key_id, &1.kind, &1.value}, &1.principal_id}),
      principals: Map.new(principals, &{&1.id, &1}),
      memberships: Enum.group_by(memberships, & &1.principal_id),
      units: Map.new(units, &{&1.id, &1}),
      project_id:
        case principals do
          [principal | _] ->
            principal.project_id

          [] ->
            case units do
              [unit | _] -> unit.project_id
              [] -> nil
            end
        end
    }
  end

  @doc "Builds a global reporting directory without merging project/source claim namespaces."
  @spec global(
          identities :: [PrincipalIdentity.t()],
          principals :: [Principal.t()],
          memberships :: [Membership.t()],
          units :: [Unit.t()],
          key_projects :: %{Ecto.UUID.t() => Ecto.UUID.t()}
        ) :: t()
  def global(identities, principals, memberships, units, key_projects) do
    groups =
      Enum.map(
        [identities, principals, memberships, units],
        &Enum.group_by(&1, fn row -> row.project_id end)
      )

    projects = groups |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    children =
      Map.new(projects, fn project ->
        [claims, people, placements, departments] = Enum.map(groups, &Map.get(&1, project, []))
        child = new(claims, people, placements, departments)
        keys = for {id, ^project} <- key_projects, do: id

        {project,
         %{child | project_id: project, key_ids: MapSet.new(keys), key_projects: key_projects}}
      end)

    global = new([], principals, memberships, units)
    %{global | project_id: nil, project_mappings: children, key_projects: key_projects}
  end

  @doc "The principal a currently valid identity of `kind`/`value` is bound to."
  @spec lookup(t(), kind :: String.t(), value :: String.t() | nil) :: Ecto.UUID.t() | nil
  @spec lookup(
          mapping :: t(),
          kind :: String.t(),
          value :: String.t() | nil,
          source_key_id :: Ecto.UUID.t() | nil
        ) :: Ecto.UUID.t() | nil
  def lookup(mapping, kind, value, source_key_id \\ nil)
  def lookup(_mapping, _kind, nil, _key), do: nil
  def lookup(_mapping, _kind, "", _key), do: nil

  def lookup(%__MODULE__{identities: identities}, kind, value, key),
    do: identities[{key, kind, value}] || identities[{nil, kind, value}]
end
