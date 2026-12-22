defmodule Ixway.Demo.Seed do
  @moduledoc """
  Creates only the fictional catalog's roster and attribution identities.

  Unlike `Ixway.Org.DemoRoster`, this never assigns existing identities to
  invented people. Each employee gets one explicitly named, revoked system
  key: it supplies the observation plane's key namespace without granting
  inference access. Plaintext credentials are discarded.

  The caller must hold a context authorized by `Ixway.Demo.Safety`.
  """

  import Ecto.Query

  alias Ixway.Demo.{Catalog, Personas, Safety}
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Keys}
  alias Ixway.Org
  alias Ixway.Org.{Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Repo

  @seed_lock 1_872_604_221

  @doc "Idempotently creates the catalog roster and returns keys by employee id."
  @spec run(context :: map()) :: {:ok, map()} | {:error, term()}
  def run(context) do
    with {:ok, roster} <- roster(context), do: seed_keys(context, roster)
  end

  defp seed_keys(%{specification: %{"profile" => "showcase"}} = context, roster) do
    with {:ok, prepared} <- Personas.run(context, roster) do
      {:ok,
       %{keys: prepared.keys, employees: map_size(roster.people), units: map_size(roster.units)}}
    end
  end

  defp seed_keys(_context, roster) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock($1)", [@seed_lock])
      keys = Map.new(Catalog.employees(), &{&1.id, ensure_key(&1)})
      %{keys: keys, employees: map_size(keys), units: map_size(roster.units)}
    end)
  end

  @doc "Creates the owned reporting roster before account admission or key issuance."
  @spec roster(context :: map()) :: {:ok, map()} | {:error, term()}
  def roster(context) do
    with :ok <- Safety.validate_context(context) do
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@seed_lock])
        seed_roster(context)
      end)
    end
  end

  defp seed_roster(context) do
    units = seed_units()
    from = DateTime.add(context.anchored_at, -91 * 86_400, :second)

    people =
      Map.new(Catalog.employees(), fn employee ->
        person = ensure_person(employee)
        unit = Map.fetch!(units, employee.unit_id)
        ensure_membership(person, unit, from)
        ensure_claim(person, employee.asserted_user, from)
        {employee.id, person}
      end)

    %{people: people, units: units}
  end

  defp seed_units do
    Enum.reduce(Catalog.units(), %{}, fn item, units ->
      parent = if item.parent_id, do: Map.fetch!(units, item.parent_id)
      parent_id = parent && parent.id
      project_id = Project.default_id()

      query = from u in Unit, where: u.project_id == ^project_id and u.name == ^item.name

      query =
        if parent_id,
          do: where(query, [u], u.parent_id == ^parent_id),
          else: where(query, [u], is_nil(u.parent_id))

      unit =
        Repo.one(query) ||
          unwrap(
            Org.create_unit(%{
              project_id: project_id,
              parent_id: parent_id,
              kind: to_string(item.kind),
              name: item.name,
              roster_complete: true
            })
          )

      Map.put(units, item.id, unit)
    end)
  end

  defp ensure_person(employee) do
    Repo.get_by(Principal, external_ref: employee.asserted_user) ||
      unwrap(
        Org.create_principal(%{
          project_id: Project.default_id(),
          kind: "human",
          display_name: employee.name,
          external_ref: employee.asserted_user
        })
      )
  end

  defp ensure_membership(person, unit, from) do
    unless Repo.exists?(
             from m in Membership,
               where:
                 m.principal_id == ^person.id and m.org_unit_id == ^unit.id and
                   is_nil(m.valid_until) and m.primary
           ) do
      unwrap(
        Org.create_membership(%{
          principal_id: person.id,
          org_unit_id: unit.id,
          valid_from: from
        })
      )
    end
  end

  defp ensure_claim(person, asserted_user, from) do
    unless Repo.exists?(
             from i in PrincipalIdentity,
               where:
                 i.principal_id == ^person.id and i.kind == "asserted_user" and
                   i.value == ^asserted_user and is_nil(i.valid_until)
           ) do
      unwrap(
        Org.claim_identity(%{
          principal_id: person.id,
          kind: "asserted_user",
          value: asserted_user,
          valid_from: from
        })
      )
    end
  end

  defp ensure_key(employee) do
    name = Catalog.namespace() <> ":" <> employee.slug

    case Repo.get_by(Key, name: name) do
      nil ->
        case Keys.create_key(%{
               name: name,
               project_id: Project.default_id(),
               status: "revoked",
               raw_capture: true
             }) do
          {:ok, key, _discarded_token} -> key
          {:error, reason} -> Repo.rollback(reason)
        end

      key ->
        key
    end
  end

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Repo.rollback(reason)
end
