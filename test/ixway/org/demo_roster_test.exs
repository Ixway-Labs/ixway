defmodule Ixway.Org.DemoRosterTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.Envelope
  alias Ixway.Org
  alias Ixway.Org.{DemoRoster, Membership, Principal, PrincipalIdentity, Unit}

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "refuses production, by environment and by configuration" do
    assert {:error, :production} = DemoRoster.run(env: :prod)
    assert Repo.aggregate(Unit, :count) == 0

    Application.put_env(:ixway, :deployment, :production)
    on_exit(fn -> Application.delete_env(:ixway, :deployment) end)
    assert {:error, :production} = DemoRoster.run(env: :dev)
    assert Repo.aggregate(Unit, :count) == 0
  end

  test "builds the hierarchy, people and memberships" do
    assert {:ok, summary} = DemoRoster.run(env: :dev)
    assert summary.people == 25
    assert summary.memberships == 25

    roots = Repo.all(from u in Unit, where: is_nil(u.parent_id))
    assert length(roots) == 4
    teams = Repo.aggregate(from(u in Unit, where: not is_nil(u.parent_id)), :count)
    assert teams in 8..12
    assert summary.units == 4 + teams

    humans = Repo.all(from p in Principal, where: p.kind == "human")
    assert length(humans) == 25
    assert Enum.all?(humans, &(Org.tree() != [] and Org.list_memberships(&1.id) != []))
  end

  test "is idempotent, including claims over ledger identities" do
    {:ok, key, _} = Keys.create_key(%{name: "demo-key-#{System.unique_integer([:positive])}"})
    :ok = Org.ensure_key_principals()
    settle!(key)
    Observe.sync()

    assert {:ok, first} = DemoRoster.run(env: :dev)
    assert first.claims == 1
    assert first.agents_placed >= 1

    snapshot = counts()
    assert {:ok, second} = DemoRoster.run(env: :dev)
    assert second == %{units: 0, people: 0, memberships: 0, claims: 0, agents_placed: 0}
    assert counts() == snapshot

    # The claim makes the ledger identity resolve to a person placed in a unit.
    assert {:principal, id} =
             Org.resolve(%{key_id: nil, asserted_user: "demo-ledger-user"}, Org.mapping())

    assert %Principal{kind: "human"} = Repo.get!(Principal, id)
    assert Org.unclaimed_identities() == []
  end

  defp counts do
    {Repo.aggregate(Unit, :count), Repo.aggregate(Principal, :count),
     Repo.aggregate(Membership, :count), Repo.aggregate(PrincipalIdentity, :count)}
  end

  defp settle!(key) do
    now = DateTime.utc_now()

    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: now,
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{
        id: "demo-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header",
        assertions: %{},
        asserted_user: "demo-ledger-user"
      },
      request_body: ~s({"model":"x","messages":[]}),
      egress_path: :passthrough,
      requested_model: "demo-model",
      resolved_model: "demo-model",
      key: key,
      usage_override: %{"input_tokens" => 10, "output_tokens" => 1}
    })
  end
end
