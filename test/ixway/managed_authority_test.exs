defmodule Ixway.ManagedAuthorityTest do
  use Ixway.DataCase, async: false
  import Ixway.AuthorityFixtures
  import Ixway.OIDCFixtures
  alias Ixway.{Access, Accounts, ManagedAuthority, Management}
  alias Ixway.Egress.Pump
  alias Ixway.Gateway.{CodexAccounts, Keys}
  alias Ixway.ManagedAuthority.Requests
  alias Ixway.Management.Authority

  setup do
    {f, user, binding} = external_user_fixture()
    %{f: f, user: user, binding: binding}
  end

  test "renewal cannot change the deadline of an already accepted key", f do
    key = %Ixway.Gateway.Key{
      custody_kind: "personal",
      owner_user_id: f.user.id,
      authority_generation: 1
    }

    assert {:ok, first} = ManagedAuthority.authorize_key(key)
    Process.sleep(10)
    publish_fixture(f.f, [f.binding])
    assert {:ok, renewed} = ManagedAuthority.authorize_key(first)
    assert renewed.authority_valid_until == first.authority_valid_until
    refute ManagedAuthority.user?(Ecto.UUID.generate())
  end

  test "ordinary renewal does not invalidate still-current credentials", f do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Access.topic())
    publish_fixture(f.f, [f.binding], %{"revision" => 2})
    refute_receive {:access_changed, :all, _}, 50
    assert ManagedAuthority.user?(f.user.id)
  end

  test "admitted work has a finite total deadline and invalid limits fail closed" do
    old = Application.get_env(:ixway, Requests)

    on_exit(fn ->
      if old,
        do: Application.put_env(:ixway, Requests, old),
        else: Application.delete_env(:ixway, Requests)
    end)

    key = %Ixway.Gateway.Key{custody_kind: "system"}
    Application.put_env(:ixway, Requests, max_duration_ms: 25)

    assert {:ok, {:cut, :request_deadline}} =
             Requests.run(key, fn ->
               Pump.run(fn -> Process.sleep(:infinity) end)
             end)

    Application.put_env(:ixway, Requests, max_duration_ms: 900_001)

    assert {:error, :authority_unavailable} =
             Requests.run(key, fn -> flunk("invalid timeout admitted work") end)
  end

  test "a superseded durable watermark fences an activation delayed after commit", f do
    p = payload_fixture(f.f, [f.binding], %{"revision" => 2})

    result =
      p
      |> Map.take(~w(operation_id installation_id revision expires_at_ms node_instance))
      |> Map.put("status", "committed")

    # Model the first command pausing immediately after its durable commit.
    assert {:ok, ^result} =
             Management.command(signed(f.f, p), "authority:write", "authority.publish", p, fn _,
                                                                                              _ ->
               :ok =
                 ManagedAuthority.prepare(p["operation_id"], p["challenge"], %{
                   installation_id: f.f.id,
                   node_instance: p["node_instance"],
                   revision: 2,
                   expires_at_ms: p["expires_at_ms"],
                   security_eligible: true,
                   inference_allowed: true,
                   members: %{f.user.id => principal(f.binding)}
                 })

               Repo.query!("UPDATE managed_authority_snapshots SET revision=2")
               {:ok, result}
             end)

    # A newer committed publication has not reached this node's cache yet.
    Repo.query!("UPDATE managed_authority_snapshots SET revision=3")
    assert {:error, :fresh_challenge_required} = Authority.publish(signed(f.f, p), p)
  end

  test "lease-receipt retention preserves permanent management effects", f do
    Repo.query!(
      "UPDATE management_receipts SET inserted_at=clock_timestamp()-interval '25 hours'"
    )

    publish_fixture(f.f, [f.binding], %{"revision" => 2})

    assert Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='authority.publish'").rows ==
             [[1]]

    assert Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='directory.bind'").rows ==
             [[1]]

    assert Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='trust.bind'").rows ==
             [[1]]
  end

  test "challenge belongs to this boot and a durable receipt cannot restore a lease", f do
    payload = payload_fixture(f.f, [f.binding])
    assert {:ok, result} = Authority.publish(signed(f.f, payload), payload)
    assert {:error, :fresh_challenge_required} = Authority.publish(signed(f.f, payload), payload)
    :ok = Supervisor.terminate_child(Ixway.Supervisor, ManagedAuthority)
    {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, ManagedAuthority)
    refute ManagedAuthority.user?(f.user.id)
    assert {:error, :fresh_challenge_required} = Authority.publish(signed(f.f, payload), payload)

    assert {:ok, receipt} =
             Management.operation(
               Ixway.ManagementFixtures.assertion(f.f),
               payload["operation_id"]
             )

    assert hd(receipt["receipts"])["result"] == result
    publish_fixture(f.f, [f.binding])
    assert ManagedAuthority.user?(f.user.id)
  end

  test "reordered projections, reused revisions, foreign nodes and prolonged validity are denied",
       f do
    publish_fixture(f.f, [f.binding], %{"revision" => 3})

    for change <- [
          %{"revision" => 2},
          %{"revision" => 3, "inference_allowed" => false},
          %{"revision" => 4, "node_instance" => Ecto.UUID.generate()},
          %{"revision" => 4, "expires_at_ms" => System.system_time(:millisecond) + 70_000}
        ] do
      payload = payload_fixture(f.f, [f.binding], change)
      assert {:error, _} = Authority.publish(signed(f.f, payload), payload)
    end

    assert ManagedAuthority.user?(f.user.id)
  end

  test "security suspension denies browsing while inference suspension retains eligible browsing",
       f do
    key = %Ixway.Gateway.Key{custody_kind: "system"}
    publish_fixture(f.f, [f.binding], %{"revision" => 2, "inference_allowed" => false})
    assert ManagedAuthority.user?(f.user.id)
    assert :error = ManagedAuthority.authorize_key(key)
    publish_fixture(f.f, [f.binding], %{"revision" => 3, "security_eligible" => false})
    refute ManagedAuthority.user?(f.user.id)
    assert :error = ManagedAuthority.authorize_key(key)
    refute Access.scope(f.user)
  end

  test "account epoch revokes existing sessions without granting fresh authentication", f do
    {token, _} = external_session_fixture(f.binding)
    principal = Map.put(principal(f.binding), "session_epoch", 2)
    publish_fixture(f.f, [], %{"revision" => 2, "principals" => [principal]})
    refute Accounts.get_user_by_session_token(token)
    {replacement, user} = external_session_fixture(f.binding)
    assert replacement != token
    assert user.auth_evidence["managed_authority"]["session_epoch"] == 2
  end

  test "last-owner offboarding clears custody and rejoin cannot recreate ownership", f do
    Repo.query!("UPDATE users SET role='operator',content_read=true WHERE id=$1::text::uuid", [
      f.user.id
    ])

    {token, user} = external_session_fixture(f.binding)

    {:ok, key, _} =
      Keys.create_key(Access.scope(user), %{
        name: "offboard-#{f.user.id}",
        custody_kind: "personal",
        owner_user_id: f.user.id
      })

    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    assert {:ok, contribution} =
             Ixway.Codex.Accounts.import(Map.put(attrs, "contributor_user_id", f.user.id))

    denied =
      principal(f.binding) |> Map.put("eligible", false) |> Map.put("membership_generation", 2)

    publish_fixture(f.f, [], %{"revision" => 2, "principals" => [denied]})
    refute Accounts.get_user_by_session_token(token)
    refute ManagedAuthority.user?(f.user.id)
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "revoked"
    assert Repo.get!(Ixway.Codex.Account, contribution.id).state == "paused"
    assert CodexAccounts.get(contribution.id).state == "paused"
    returned = denied |> Map.put("eligible", true) |> Map.put("membership_generation", 3)
    publish_fixture(f.f, [], %{"revision" => 3, "principals" => [returned]})
    refute ManagedAuthority.user?(f.user.id)
    current = Accounts.get_user!(f.user.id)
    assert current.role == "member"
    refute current.content_read
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "revoked"
  end

  test "an outer transaction cannot activate authority that might roll back", f do
    payload = payload_fixture(f.f, [f.binding])

    assert {:ok, {:error, :nested_transaction}} =
             Repo.transaction(fn ->
               Authority.publish(signed(f.f, payload), payload)
             end)
  end

  test "an explicit security suspension fences a prepared publication", f do
    {:ok, challenge} = ManagedAuthority.challenge()
    operation = Ecto.UUID.generate()

    assert :ok =
             ManagedAuthority.prepare(operation, challenge["challenge"], %{
               installation_id: f.f.id,
               node_instance: challenge["node_instance"],
               revision: 9,
               expires_at_ms: System.system_time(:millisecond) + 45_000,
               security_eligible: true,
               inference_allowed: true,
               members: %{f.user.id => principal(f.binding)}
             })

    :ok = ManagedAuthority.suspend()
    assert {:error, :fresh_challenge_required} = ManagedAuthority.activate(operation)
    refute ManagedAuthority.installation?()
  end

  test "original expiry denies new work but lets an admitted ordinary request finish", f do
    now = System.system_time(:millisecond)
    publish_fixture(f.f, [f.binding], %{"issued_at_ms" => now, "expires_at_ms" => now + 6_200})
    parent = self()

    task =
      Task.async(fn ->
        Requests.run(%Ixway.Gateway.Key{custody_kind: "system"}, fn ->
          Pump.run(fn ->
            send(parent, {:producer, self()})

            receive do
              :finish -> :finished
            end
          end)
        end)
      end)

    assert_receive {:producer, producer}
    Process.sleep(1_250)
    refute ManagedAuthority.user?(f.user.id)

    assert {:error, :authority_unavailable} =
             ManagedAuthority.authorize_key(%Ixway.Gateway.Key{custody_kind: "system"})

    assert Task.yield(task, 0) == nil
    send(producer, :finish)
    assert {:ok, {:ok, :finished}} = Task.await(task)
  end

  test "restarting either authority process cuts already running work", f do
    parent = self()

    for server <- [Ixway.ManagedAuthority.Requests, ManagedAuthority] do
      task =
        Task.async(fn ->
          Requests.run(%Ixway.Gateway.Key{custody_kind: "system"}, fn ->
            Pump.run(fn ->
              send(parent, :request_started)
              Process.sleep(:infinity)
            end)
          end)
        end)

      assert_receive :request_started
      :ok = Supervisor.terminate_child(Ixway.Supervisor, server)
      {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, server)
      assert {:ok, {:cut, :authority_unavailable}} = Task.await(task)

      if server == ManagedAuthority do
        refute ManagedAuthority.user?(f.user.id)
        publish_fixture(f.f, [f.binding])
      end
    end
  end
end
