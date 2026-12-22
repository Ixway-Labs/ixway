defmodule IxwayWeb.Plugs.GatewayOnPremPlacementTest do
  use Ixway.DataCase, async: false
  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Fleet.EnginePoller

  alias Ixway.Gateway.{
    Dispatch,
    EngineCapacity,
    Forwarding,
    InFlight,
    Keys,
    ModelAlias,
    Registry,
    Utilization
  }

  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Pricing.ResourceWindow
  alias IxwayWeb.Plugs.Gateway

  @model "claude-onprem-test"
  @local "onprem-local-test"
  @cloud "onprem-cloud-test"
  @intent "ixway/onprem-test"

  defmodule BarrierUpstream do
    @behaviour Plug
    def init(owner), do: owner

    def call(conn, owner) do
      send(owner, {:cloud_waiting, self()})

      receive do
        :release ->
          Plug.Conn.send_resp(
            conn,
            529,
            ~s({"type":"error","error":{"type":"overloaded_error","message":"busy"}})
          )
      after
        5_000 -> Plug.Conn.send_resp(conn, 504, "timeout")
      end
    end
  end

  setup do
    Ixway.GlobalState.isolate()
    :sys.suspend(EnginePoller)
    EngineCapacity.reset()
    original = Application.get_env(:ixway, Ixway.Gateway)
    local = StubProvider.start(always: "happy-json", notify: self())
    cloud = StubProvider.start(always: "error-529", notify: self())

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: @local,
          dialect: :anthropic,
          engine: :ollama,
          location: :local,
          base_url: local,
          auth: :none,
          models: [@model],
          max_parallel: 1
        },
        %{
          id: @cloud,
          dialect: :anthropic,
          engine: :cloud,
          location: :cloud,
          base_url: cloud,
          auth: :none,
          models: [@model]
        }
      ],
      aliases: [],
      intents: [
        %{
          name: @intent,
          capability: :standard,
          pin: false,
          placement: :enforce,
          local_first: true,
          targets: [%{backend: @local, model: @model}, %{backend: @cloud, model: @model}]
        }
      ],
      declared_capabilities:
        for(
          id <- [@local, @cloud],
          do: %{backend: id, model: @model, class: :standard, capabilities: [:completion, :tools]}
        ),
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()
    {:ok, key, token} = Keys.create_key(%{name: "onprem-#{System.unique_integer([:positive])}"})

    on_exit(fn ->
      Observe.sync()
      SettingsCache.delete("routing.dispatch")
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      EngineCapacity.reset()
      :sys.resume(EnginePoller)
      EnginePoller.reset()
    end)

    %{key: key, token: token}
  end

  test "failed cloud diversion reconsiders a saturated local once before any response bytes", %{
    token: token
  } do
    held = InFlight.checkout(@local)
    session = session()
    response = proxy(token, session)
    assert response.status == 200
    assert_receive {:stub_hit, "error-529", _}
    assert_receive {:stub_hit, "happy-json", _}
    refute_receive {:stub_hit, _, _}
    row = settled(session)
    assert row.backend_id == @local

    assert row.routing_decision["feature_values"]["local_reconsideration"] == [
             %{"backend" => @local, "model" => @model}
           ]

    assert Enum.map(row.routing_decision["attempts"], & &1["outcome"]["kind"]) == [
             "diverted",
             "upstream_error",
             "relayed"
           ]

    InFlight.checkin(held)
  end

  test "existing routing with placement off does not gain implicit local replay", %{token: token} do
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | placement: :off, local_first: false})
    held = InFlight.checkout(@local)
    response = proxy(token, session())
    assert response.status == 529
    assert_receive {:stub_hit, "error-529", _}
    refute_receive {:stub_hit, "happy-json", _}
    InFlight.checkin(held)
  end

  test "fresh external queue pressure diverts to cloud even with zero gateway depth", %{
    token: token
  } do
    local = enable_telemetry()
    cloud = StubProvider.start(always: "happy-json", notify: self())
    {:ok, backend} = Registry.backend(@cloud)
    Registry.put_backend(%{backend | base_url: cloud})
    observe_engine(local, %{queued_requests: 1}, 1)
    assert InFlight.depth(@local) == 0
    session = session()
    assert proxy(token, session).status == 200
    row = settled(session)
    assert row.backend_id == @cloud

    assert [
             %{
               "outcome" => %{
                 "kind" => "engine_pressure",
                 "status" => "fresh",
                 "queued_requests" => 1
               }
             },
             %{"outcome" => %{"kind" => "relayed"}}
           ] = row.routing_decision["attempts"]

    assert row.routing_decision["feature_values"]["engine_pressure_checks"] != []
  end

  test "missing and stale engine observations preserve local-first routing", %{token: token} do
    local = enable_telemetry()
    missing = session()
    assert proxy(token, missing).status == 200
    assert settled(missing).backend_id == @local

    observe_engine(
      local,
      %{queued_requests: 1, observed_at: DateTime.add(DateTime.utc_now(), -10, :second)},
      1
    )

    stale = session()
    assert proxy(token, stale).status == 200
    row = settled(stale)
    assert row.backend_id == @local

    assert [%{"status" => "stale"}] =
             row.routing_decision["feature_values"]["engine_pressure_checks"]

    refute_receive {:stub_hit, "error-529", _}
  end

  test "shadow placement does not divert on fresh external pressure", %{token: token} do
    local = enable_telemetry()
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | placement: :shadow})
    observe_engine(local, %{queued_requests: 1}, 1)
    session = session()
    assert proxy(token, session).status == 200
    assert settled(session).backend_id == @local
    refute_receive {:stub_hit, "error-529", _}
  end

  test "a stream's in-band error never replays onto a deferred local", %{token: token} do
    stream = StubProvider.start(always: "mid-stream-error", notify: self())
    {:ok, cloud} = Registry.backend(@cloud)
    Registry.put_backend(%{cloud | base_url: stream})
    held = InFlight.checkout(@local)
    session = session()
    assert proxy(token, session, true).status == 200
    assert_receive {:stub_hit, "mid-stream-error", _}
    refute_receive {:stub_hit, "happy-json", _}
    assert settled(session).status == "upstream_error"
    InFlight.checkin(held)
  end

  test "a second endpoint on the same GPU cannot bypass a shared occupied permit", %{token: token} do
    for id <- [@local, @cloud] do
      {:ok, backend} = Registry.backend(id)
      Registry.put_backend(%{backend | resource_group: "onprem-shared-test"})
    end

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{
               "resource:onprem-shared-test" => %{"limit" => 1, "wait_ms" => 0}
             })

    {:ok, lease, 0} = Dispatch.acquire("resource:onprem-shared-test", :interactive, 0)
    response = proxy(token, session())
    assert response.status == 429
    assert Dispatch.snapshot("resource:onprem-shared-test").active == 1
    refute_receive {:stub_hit, _, _}
    Dispatch.release(lease)
    assert Dispatch.snapshot("resource:onprem-shared-test").active == 0
  end

  test "a queued request cannot cross a deployment drain after its permit opens", %{token: token} do
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | targets: [%{backend: @local, model: @model}]})

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 1_000}})

    {:ok, lease, 0} = Dispatch.acquire(@local, :interactive, 0)
    session = session()

    task =
      Task.async(fn ->
        receive do
          :begin -> proxy(token, session)
        end
      end)

    pid = task.pid
    :erlang.trace(pid, true, [:send])
    send(pid, :begin)

    try do
      assert_receive {:trace, ^pid, :send, {:"$gen_call", _, {:wait, @local, _, _, _}}, _}
      {:ok, backend} = Registry.backend(@local)
      Registry.put_backend(%{backend | lifecycle: :draining})
      Dispatch.release(lease)
      assert Task.await(task).status == 429
      assert Dispatch.snapshot(@local).active == 0
      refute_receive {:stub_hit, _, _}
      row = settled(session)

      assert List.last(row.routing_decision["attempts"])["outcome"]["reason"] ==
               "deployment_changed"
    after
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:send])
      Dispatch.release(lease)
    end
  end

  test "hard capacity diversion retries local once after cloud fails", %{token: token} do
    server =
      start_supervised!({Bandit, plug: {BarrierUpstream, self()}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, cloud} = Registry.backend(@cloud)
    Registry.put_backend(%{cloud | base_url: "http://127.0.0.1:#{port}"})

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 0}})

    {:ok, lease, 0} = Dispatch.acquire(@local, :interactive, 0)
    session = session()
    task = Task.async(fn -> proxy(token, session) end)
    assert_receive {:cloud_waiting, cloud_pid}, 2_000
    Dispatch.release(lease)
    send(cloud_pid, :release)
    assert Task.await(task).status == 200
    row = settled(session)
    assert row.backend_id == @local

    assert Enum.map(row.routing_decision["attempts"], & &1["outcome"]["kind"]) ==
             ["capacity", "upstream_error", "relayed"]
  end

  test "immediate local reconsideration refuses a revoked key", %{key: key, token: token} do
    assert_reconsideration_refused(token, fn ->
      assert {:ok, _} = Keys.revoke_key(key.name)
    end)
  end

  test "immediate local reconsideration refuses removed intent scope", %{key: key, token: token} do
    assert_reconsideration_refused(token, fn ->
      assert {:ok, _} = Keys.update_key(key.name, %{allowed_intents: []})
    end)
  end

  test "local reconsideration cannot dispatch after its latency deadline", %{token: token} do
    server =
      start_supervised!({Bandit, plug: {BarrierUpstream, self()}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, cloud} = Registry.backend(@cloud)
    Registry.put_backend(%{cloud | base_url: "http://127.0.0.1:#{port}"})
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | latency: 1})
    held = InFlight.checkout(@local)
    task = Task.async(fn -> proxy(token, session()) end)
    assert_receive {:cloud_waiting, cloud_pid}, 2_000
    # Simulate upstream latency beyond the declared SLO before a buffered failure.
    Process.sleep(20)
    InFlight.checkin(held)
    send(cloud_pid, :release)
    assert Task.await(task).status == 529
    refute_receive {:stub_hit, "happy-json", _}
  end

  test "queued deployment identity changes prevent stale upstream execution", %{token: token} do
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | targets: [%{backend: @local, model: @model}]})

    for changes <- [
          %{credentials: [%{id: "rotated", auth: {:bearer, "test-secret"}}]},
          %{provider_options: [temperature: 0.2]},
          %{upstream_path: "/new/messages"},
          %{forwarding: %{Forwarding.default() | trace_context: :preserve}},
          %{forwarding: %{Forwarding.default() | deny_query: :all}},
          %{engine: :vllm},
          %{models: []}
        ] do
      {:ok, original} = Registry.backend(@local)
      queued_change(token, @intent, fn -> Registry.put_backend(struct!(original, changes)) end)
      Registry.put_backend(original)
    end
  end

  test "queued intent membership and residency changes are authoritative", %{token: token} do
    {:ok, intent} = Registry.intent(@intent)
    original = %{intent | targets: [%{backend: @local, model: @model}]}
    Registry.put_intent(original)

    queued_change(token, @intent, fn ->
      Registry.put_intent(%{original | targets: [%{backend: @cloud, model: @model}]})
    end)

    Registry.put_intent(original)
    {:ok, backend} = Registry.backend(@local)
    Registry.put_backend(%{backend | location: :cloud})

    queued_change(token, @intent, fn ->
      Registry.put_intent(%{original | residency: :local_only})
    end)
  end

  test "explicit model removed while queued cannot dispatch", %{token: token} do
    # Exclude the second backend so the explicit request waits on this one.
    {:ok, cloud} = Registry.backend(@cloud)
    Registry.put_backend(%{cloud | models: [], served_models: MapSet.new()})

    queued_change(token, @model, fn ->
      {:ok, backend} = Registry.backend(@local)
      Registry.put_backend(%{backend | models: [], served_models: MapSet.new()})
    end)
  end

  test "queued alias target removal cannot dispatch", %{token: token} do
    alias_name = "claude-onprem-alias"
    snapshot = Registry.snapshot()

    model_alias = %ModelAlias{
      name: alias_name,
      targets: [%{backend: @local, model: @model}]
    }

    Registry.restore(%{snapshot | aliases: Map.put(snapshot.aliases, alias_name, model_alias)})

    queued_change(token, alias_name, fn ->
      current = Registry.snapshot()
      Registry.restore(%{current | aliases: Map.delete(current.aliases, alias_name)})
    end)
  end

  test "environment credentials are resolved after the capacity wait", %{token: token} do
    var = "IXWAY_QUEUED_AUTH_TEST"
    original_env = System.get_env(var)

    on_exit(fn ->
      if original_env, do: System.put_env(var, original_env), else: System.delete_env(var)
    end)

    System.put_env(var, "before-wait-test-key")
    {:ok, backend} = Registry.backend(@local)
    Registry.put_backend(%{backend | auth: {:bearer, {:env, var}}})
    {:ok, intent} = Registry.intent(@intent)
    Registry.put_intent(%{intent | targets: [%{backend: @local, model: @model}]})

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 2_000}})

    {:ok, lease, 0} = Dispatch.acquire(@local, :interactive, 0)

    task =
      Task.async(fn ->
        receive do
          :begin -> proxy(token, session())
        end
      end)

    pid = task.pid
    :erlang.trace(pid, true, [:send])
    send(pid, :begin)

    try do
      assert_receive {:trace, ^pid, :send, {:"$gen_call", _, {:wait, @local, _, _, _}}, _}, 2_000
      System.put_env(var, "after-wait-test-key")
      Dispatch.release(lease)
      assert Task.await(task).status == 200
      assert_receive {:stub_hit, "happy-json", %{headers: headers}}

      assert Enum.filter(headers, &(elem(&1, 0) == "authorization")) == [
               {"authorization", "Bearer after-wait-test-key"}
             ]
    after
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:send])
      Dispatch.release(lease)
    end
  end

  test "failed local attempts retain immutable resource usage after cloud succeeds", %{
    token: token
  } do
    local = StubProvider.start(always: "error-529", notify: self())
    cloud = StubProvider.start(always: "happy-json", notify: self())
    {:ok, backend} = Registry.backend(@local)

    cost = %{
      idle_watts: 10,
      peak_watts: 100,
      usd_per_kwh: 0.2,
      capital_usd: 2000,
      amortization_months: 36
    }

    Registry.put_backend(%{
      backend
      | base_url: local,
        resource_group: "immutable-host",
        cost_model: cost
    })

    {:ok, backend} = Registry.backend(@cloud)
    Registry.put_backend(%{backend | base_url: cloud})
    Phoenix.PubSub.subscribe(Ixway.PubSub, Observe.tail_topic())
    session = session()
    assert proxy(token, session).status == 200
    row = settled(session)
    assert row.backend_id == @cloud
    assert_receive {:gateway_request, %{id: id, local_resource_usage: usage}}
    assert id == row.id
    usage = usage |> Jason.encode!() |> Jason.decode!()
    assert usage["complete"]
    assert [interval] = usage["intervals"]
    assert interval["backend_id"] == @local
    assert interval["resource_key"] == "resource:immutable-host"
    assert interval["cost_model"]["capital_usd"] == 2000
    assert {:ok, _, _} = DateTime.from_iso8601(interval["upstream_started_at"])
    assert {:ok, _, _} = DateTime.from_iso8601(interval["completed_at"])
    assert {:ok, windows} = ResourceWindow.snapshots()
    assert windows["resource:immutable-host"].interval_count == 1
  end

  test "declared serial capacity and permits cannot price physical allocation", %{token: token} do
    {:ok, backend} = Registry.backend(@local)

    Registry.put_backend(%{
      backend
      | cost_model: %{
          idle_watts: 10,
          peak_watts: 100,
          usd_per_kwh: 0.2,
          capital_usd: 2000,
          amortization_months: 36
        }
    })

    Utilization.put_window(@local, 600_000, 300_000)

    for configured <- [false, true] do
      if configured,
        do: Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 0}})

      session = session()
      assert proxy(token, session).status == 200
      row = settled(session)
      assert row.unpriced
      assert row.cost_usd == nil

      assert [%{"ledger_basis_complete" => false}] =
               row.routing_decision["feature_values"]["local_resource_usage"]["intervals"]
    end
  end

  defp assert_reconsideration_refused(token, change) do
    server =
      start_supervised!({Bandit, plug: {BarrierUpstream, self()}, port: 0, ip: {127, 0, 0, 1}})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, cloud} = Registry.backend(@cloud)
    Registry.put_backend(%{cloud | base_url: "http://127.0.0.1:#{port}"})

    assert {:ok, _} =
             Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 0}})

    {:ok, lease, 0} = Dispatch.acquire(@local, :interactive, 0)
    session = session()
    task = Task.async(fn -> proxy(token, session) end)

    try do
      assert_receive {:cloud_waiting, cloud_pid}, 2_000
      change.()
      Dispatch.release(lease)
      send(cloud_pid, :release)

      assert Task.await(task).status == 403
      refute_receive {:stub_hit, "happy-json", _}
      assert Dispatch.snapshot(@local).active == 0
      row = settled(session)

      assert List.last(row.routing_decision["attempts"])["outcome"] == %{
               "kind" => "skipped",
               "reason" => "authorization_changed"
             }
    after
      Dispatch.release(lease)
    end
  end

  defp queued_change(token, model, change) do
    assert {:ok, _} =
             Settings.put("routing.dispatch", %{@local => %{"limit" => 1, "wait_ms" => 2_000}})

    {:ok, lease, 0} = Dispatch.acquire(@local, :interactive, 0)
    session = session()

    task =
      Task.async(fn ->
        receive do
          :begin -> proxy(token, session, false, model)
        end
      end)

    pid = task.pid
    :erlang.trace(pid, true, [:send])
    send(pid, :begin)

    try do
      assert_receive {:trace, ^pid, :send, {:"$gen_call", _, {:wait, @local, _, _, _}}, _}, 2_000
      change.()
      Dispatch.release(lease)
      assert Task.await(task).status == 429
      refute_receive {:stub_hit, _, _}

      assert List.last(settled(session).routing_decision["attempts"])["outcome"]["reason"] ==
               "deployment_changed"
    after
      if Process.alive?(pid), do: :erlang.trace(pid, false, [:send])
      Dispatch.release(lease)
    end
  end

  defp proxy(token, session, stream \\ false, model \\ @intent) do
    body =
      Jason.encode!(%{
        "model" => model,
        "max_tokens" => 32,
        "stream" => stream,
        "messages" => [%{"role" => "user", "content" => "hello"}]
      })

    conn(:post, "/v1/messages", body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("x-ixway-session-id", session)
    |> Gateway.call([])
  end

  defp session, do: "onprem-session-#{System.unique_integer([:positive])}"

  defp enable_telemetry do
    {:ok, backend} = Registry.backend(@local)
    local = %{backend | telemetry: %{"enabled" => true, "stale_ms" => 5_000}}
    Registry.put_backend(local)
    local
  end

  defp observe_engine(backend, fields, sequence) do
    EngineCapacity.ingest_batch([
      EngineCapacity.envelope(backend, {:ok, fields}, {1, 1}, sequence)
    ])
  end

  defp settled(session) do
    Observe.sync()
    Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
  end
end
