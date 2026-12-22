defmodule Ixway.Org.RoutingPolicy.ProjectorTest do
  @moduledoc """
  ADR-0086 decision 4: the projection is boot-warm, event-applied and
  sweep-bounded, and an org mutation reaches the gateway's table without an
  operator.

  Started with `events: true` because the suite runs under
  `warm_caches: false` — the point of the flag is that a test opts in
  explicitly rather than the environment deciding for it. `async: false`: the
  projection's task writes a node-global ETS table and needs the shared
  sandbox.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Admin
  alias Ixway.Gateway.RoutingPolicy
  alias Ixway.Org
  alias Ixway.Org.PrincipalIdentity
  alias Ixway.Org.RoutingPolicy.Projector

  setup do
    RoutingPolicy.ensure_table()
    RoutingPolicy.reset()
    on_exit(&RoutingPolicy.reset/0)

    # A distinct name: the application supervisor already runs one under
    # `Projector`, with events off because the suite runs `warm_caches:
    # false`. This one opts in, which is what the flag exists for.
    start_supervised!({Projector, name: __MODULE__.UnderTest, events: true, sweep: false})

    :ok
  end

  test "a sweep tick that finds a projection in flight skips rather than queueing one" do
    # The sweep is a backstop for the effective-dated changes nothing
    # announces. Setting `rerun?` here is how a slow database becomes a spin:
    # every tick lands on the running task and every completion starts the
    # next, scanning back to back against the database that was already slow
    # enough to cause it.
    state = %{events?: true, pending: nil, task_ref: make_ref(), rerun?: false}

    assert {:noreply, kept} = Projector.handle_info(:sweep, state)

    assert kept.task_ref == state.task_ref
    refute kept.rerun?
  end

  test "an org change re-projects into the gateway's table" do
    {:ok, unit} = Org.create_unit(%{name: "Platform-#{unique()}"})
    {:ok, key, _token} = Admin.create_key(%{name: "projector-#{unique()}"})
    principal = key_principal!(key.id)

    {:ok, _membership} =
      Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

    # The membership event has already fired; the entry can only appear
    # because of the write below, since until it the unit carries no default.
    {:ok, _updated} = Org.update_unit(unit.id, %{default_intent: "ixway/auto"})

    assert :ok =
             Ixway.TestSync.await(__MODULE__.UnderTest, fn ->
               match?({:ok, %{level: :unit, intent: "ixway/auto"}}, RoutingPolicy.lookup(key.id))
             end)
  end

  test "clearing a default removes the entry rather than leaving it stale" do
    {:ok, unit} = Org.create_unit(%{name: "Legal-#{unique()}", default_intent: "ixway/frontier"})
    {:ok, key, _token} = Admin.create_key(%{name: "projector-#{unique()}"})
    principal = key_principal!(key.id)

    {:ok, _membership} =
      Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

    assert :ok =
             Ixway.TestSync.await(__MODULE__.UnderTest, fn ->
               match?({:ok, %{intent: "ixway/frontier"}}, RoutingPolicy.lookup(key.id))
             end)

    {:ok, _updated} = Org.update_unit(unit.id, %{default_intent: nil})

    assert :ok =
             Ixway.TestSync.await(__MODULE__.UnderTest, fn ->
               RoutingPolicy.lookup(key.id) == :none
             end)
  end

  describe "the change topic" do
    setup do
      Phoenix.PubSub.subscribe(Ixway.PubSub, Org.topic())
      :ok
    end

    test "create_unit announces itself" do
      {:ok, unit} = Org.create_unit(%{name: "Announced-#{unique()}"})

      assert_receive {Org, _node, {:changed, :unit, id}}
      assert id == unit.id
    end

    test "update_principal announces itself" do
      {:ok, principal} =
        Org.create_principal(%{kind: "human", display_name: "Ann-#{unique()}"})

      assert_receive {Org, _node, {:changed, :principal, _created}}

      {:ok, _updated} = Org.update_principal(principal.id, %{default_intent: "ixway/auto"})

      assert_receive {Org, _node, {:changed, :principal, id}}
      assert id == principal.id
    end

    test "create_membership announces itself" do
      {:ok, unit} = Org.create_unit(%{name: "Placed-#{unique()}"})

      {:ok, principal} =
        Org.create_principal(%{kind: "human", display_name: "Mem-#{unique()}"})

      {:ok, membership} =
        Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

      assert_receive {Org, _node, {:changed, :membership, id}}
      assert id == membership.id
    end

    test "claim_identity announces itself" do
      {:ok, principal} =
        Org.create_principal(%{kind: "human", display_name: "Claim-#{unique()}"})

      {:ok, identity} =
        Org.claim_identity(%{
          principal_id: principal.id,
          kind: "asserted_user",
          value: "user-#{unique()}"
        })

      assert_receive {Org, _node, {:changed, :identity, id}}
      assert id == identity.id
    end

    test "a failed write announces nothing" do
      assert {:error, _changeset} = Org.create_unit(%{name: ""})

      refute_receive {Org, _node, {:changed, :unit, _id}}
    end
  end

  defp unique, do: System.unique_integer([:positive])

  defp key_principal!(key_id) do
    Repo.one!(
      from i in PrincipalIdentity,
        where: i.kind == "virtual_key" and i.value == ^key_id,
        select: i.principal_id
    )
    |> then(&Repo.get!(Ixway.Org.Principal, &1))
  end
end
