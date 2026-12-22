defmodule Ixway.Org.DemoRoster do
  @moduledoc """
  A plausible demo hierarchy for development, so by-unit views have something
  to show: four business units with sub-teams, twenty-five people placed in
  them, and identity claims binding ledger identities already present
  (account uuids, asserted users, the personal keys' agents) to those people.

  Development data only. `run/1` refuses a production environment and a
  deployment that declares itself one (`config :ixway, :deployment,
  :production`). It is idempotent: every row is found by a stable key (unit
  name under its parent, `external_ref` of `demo:<slug>`, an existing current
  membership, an existing claim), so a second run creates nothing and a run
  after new traffic only claims the identities that appeared since.

  Calls the unchecked `Ixway.Org` commands: this is an operator task on the
  node's own database, not a request made on someone's behalf.
  """

  import Ecto.Query

  alias Ixway.Execution.Project
  alias Ixway.Org
  alias Ixway.Org.{Membership, Principal, Unit}
  alias Ixway.Repo

  @history_days 90

  @structure [
    {"Engineering", ["Platform", "Product", "Data"]},
    {"Sales", ["Enterprise", "Mid-market", "Partnerships"]},
    {"Support", ["Tier 1", "Tier 2"]},
    {"Operations", ["Finance", "IT"]}
  ]

  @people [
    "Avery Chen",
    "Blair Okafor",
    "Casey Lindqvist",
    "Dana Moreau",
    "Emery Watanabe",
    "Finley Brandt",
    "Gray Adeyemi",
    "Harper Novak",
    "Indigo Reyes",
    "Jules Ferreira",
    "Kai Andersson",
    "Lena Petrov",
    "Milan Haddad",
    "Noor Castellano",
    "Orla Whitfield",
    "Pia Suzuki",
    "Quinn Abara",
    "Remy Dubois",
    "Sage Kowalski",
    "Tariq Lindgren",
    "Uma Varga",
    "Vic Hartmann",
    "Wren Oyelaran",
    "Xan Moretti",
    "Yuki Bergstrom"
  ]

  @type summary :: %{
          units: non_neg_integer(),
          people: non_neg_integer(),
          memberships: non_neg_integer(),
          claims: non_neg_integer(),
          agents_placed: non_neg_integer()
        }

  @doc """
  Creates what is missing and returns how much of each it created.

  Options: `:env` (default `Mix.env()`, for tests), `:now`.
  """
  @spec run(opts :: [env: atom(), now: DateTime.t()]) ::
          {:ok, summary()} | {:error, :production}
  def run(opts \\ []) do
    env = Keyword.get_lazy(opts, :env, fn -> Mix.env() end)

    if env == :prod or Application.get_env(:ixway, :deployment) == :production do
      {:error, :production}
    else
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      units = ensure_units()
      {people, placed} = ensure_people(units, now)
      agents = place_agents(units, people, now)
      claims = claim_identities(people, now)

      {:ok,
       %{
         units: units.created,
         people: people_created(people),
         memberships: placed,
         claims: claims,
         agents_placed: agents
       }}
    end
  end

  defp ensure_units do
    {leaves, created} =
      Enum.reduce(@structure, {[], 0}, fn {root, teams}, {leaves, created} ->
        {root_unit, root_new} = ensure_unit(root, nil)

        Enum.reduce(teams, {leaves, created + root_new}, fn team, {leaves, created} ->
          {unit, new} = ensure_unit(team, root_unit.id)
          {[unit | leaves], created + new}
        end)
      end)

    %{leaves: Enum.reverse(leaves), created: created}
  end

  defp ensure_unit(name, parent_id) do
    query =
      from u in Unit,
        where: u.name == ^name and u.project_id == ^Project.default_id()

    query =
      if parent_id,
        do: where(query, [u], u.parent_id == ^parent_id),
        else: where(query, [u], is_nil(u.parent_id))

    case Repo.one(query) do
      nil ->
        attrs = if parent_id, do: %{name: name, parent_id: parent_id}, else: %{name: name}
        {:ok, unit} = Org.create_unit(attrs)
        {unit, 1}

      unit ->
        {unit, 0}
    end
  end

  # Returns `{[{principal, unit, created?}], memberships_created}`.
  defp ensure_people(%{leaves: leaves}, now) do
    from = DateTime.add(now, -@history_days * 86_400, :second)
    count = length(leaves)

    rows =
      @people
      |> Enum.with_index()
      |> Enum.map(fn {name, index} ->
        unit = Enum.at(leaves, rem(index, count))
        ref = "demo:" <> (name |> String.downcase() |> String.replace(" ", "-"))
        {principal, created?} = ensure_person(name, ref)
        {principal, unit, created?}
      end)

    placed =
      Enum.count(rows, fn {principal, unit, _} -> ensure_membership(principal, unit, from) end)

    {rows, placed}
  end

  defp people_created(people), do: Enum.count(people, fn {_p, _u, created?} -> created? end)

  defp ensure_person(name, ref) do
    case Repo.one(from p in Principal, where: p.external_ref == ^ref) do
      nil ->
        {:ok, principal} =
          Org.create_principal(%{kind: "human", display_name: name, external_ref: ref})

        {principal, true}

      principal ->
        {principal, false}
    end
  end

  # True when it created the membership.
  defp ensure_membership(principal, unit, from) do
    if Repo.exists?(from m in Membership, where: m.principal_id == ^principal.id and m.primary) do
      false
    else
      {:ok, _} =
        Org.create_membership(%{
          principal_id: principal.id,
          org_unit_id: unit.id,
          valid_from: from
        })

      true
    end
  end

  # Personal-key agents are the people's own harnesses: put each agent that
  # has no unit under a person's team and name that person its owner, so its
  # spend reads in the unit rather than as unplaced.
  defp place_agents(%{leaves: _}, people, now) do
    from = DateTime.add(now, -@history_days * 86_400, :second)
    humans = Enum.map(people, fn {principal, unit, _} -> {principal, unit} end)

    agents =
      Repo.all(
        from p in Principal,
          left_join: m in Membership,
          on: m.principal_id == p.id,
          where: p.kind == "agent" and is_nil(m.id) and p.status == "active",
          order_by: p.display_name
      )

    agents
    |> Enum.with_index()
    |> Enum.count(fn {agent, index} ->
      {owner, unit} = Enum.at(humans, rem(index, length(humans)))

      {:ok, _} =
        Org.create_membership(%{principal_id: agent.id, org_unit_id: unit.id, valid_from: from})

      if is_nil(agent.owner_principal_id),
        do: {:ok, _} = Org.update_principal(agent.id, %{owner_principal_id: owner.id})

      true
    end)
  end

  # Unclaimed asserted users and account uuids go to people in spend order.
  defp claim_identities(people, now) do
    from = DateTime.add(now, -@history_days * 86_400, :second)
    humans = Enum.map(people, fn {principal, _unit, _} -> principal end)

    [from: from, mapping: Org.mapping()]
    |> Org.unclaimed_identities()
    |> Enum.filter(&(&1.kind in ["asserted_user", "account_uuid"]))
    |> Enum.with_index()
    |> Enum.count(fn {identity, index} ->
      person = Enum.at(humans, rem(index, length(humans)))

      match?(
        {:ok, _},
        Org.claim_identity(%{principal_id: person.id, kind: identity.kind, value: identity.value})
      )
    end)
  end
end
