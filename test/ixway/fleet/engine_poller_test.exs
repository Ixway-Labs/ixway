defmodule Ixway.Fleet.EnginePollerTest do
  use ExUnit.Case, async: false

  alias Ixway.Fleet.{EngineAdapter, EnginePoller}
  alias Ixway.Gateway.{Backend, EngineCapacity, Registry}

  defmodule Engine do
    use Plug.Router
    plug(:match)
    plug(:dispatch)

    get "/metrics" do
      send(
        conn.private.owner,
        {:engine_read, conn.request_path, get_req_header(conn, "authorization")}
      )

      if get_req_header(conn, "x-api-key") != [],
        do: send(conn.private.owner, {:api_key_read, get_req_header(conn, "x-api-key")})

      send_resp(conn, 200, "vllm:num_requests_waiting 3\nvllm:num_requests_running 2\n")
    end

    get "/api/ps" do
      send_resp(conn, 200, ~s({"models":[{"name":"warm"}]}))
    end

    get "/redirect/metrics" do
      conn |> put_resp_header("location", "/metrics") |> send_resp(302, "secret-provider-error")
    end

    get "/oversized/metrics" do
      send_resp(conn, 200, String.duplicate("x", 1_048_577))
    end

    get "/unauthorized/metrics" do
      send_resp(conn, 401, "secret-provider-error")
    end

    get "/slow/metrics" do
      send(conn.private.owner, {:engine_read, conn.request_path, []})

      receive do
        :release -> send_resp(conn, 200, "vllm:num_requests_running 0\n")
      after
        1_000 -> send_resp(conn, 200, "vllm:num_requests_running 0\n")
      end
    end

    get "/fair/:id/metrics" do
      send(conn.private.owner, {:fair_read, id, self()})

      receive do
        :release -> send_resp(conn, 200, "vllm:num_requests_running 0\n")
      after
        5_000 -> send_resp(conn, 200, "vllm:num_requests_running 0\n")
      end
    end

    get "/sglang/v1/loads" do
      timestamp = DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.to_unix()

      body =
        Jason.encode!(%{
          "loads" => [%{"timestamp" => timestamp, "num_waiting_reqs" => 5}]
        })

      send_resp(conn, 200, body)
    end

    get "/sglang-missing/v1/loads" do
      send_resp(conn, 200, ~s({"loads":[{"num_waiting_reqs":5}]}))
    end

    get "/slots-only/metrics" do
      send_resp(conn, 404, "metrics disabled")
    end

    get "/slots-only/slots" do
      send_resp(
        conn,
        200,
        ~s([{"is_processing":true,"n_ctx":4096},{"is_processing":false,"n_ctx":4096}])
      )
    end

    match _ do
      send_resp(conn, 404, "not an inference endpoint")
    end
  end

  setup do
    original = Registry.snapshot()
    EnginePoller.reset()
    EngineCapacity.reset()
    owner = self()
    plug = fn conn, opts -> Engine.call(Plug.Conn.put_private(conn, :owner, owner), opts) end
    server = start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    on_exit(fn ->
      Registry.restore(original)
      EnginePoller.reset()
      EngineCapacity.reset()
    end)

    %{url: "http://127.0.0.1:#{port}"}
  end

  test "real metadata sockets resolve auth once without redirects, retries or error bodies", %{
    url: url
  } do
    backend = backend("engine-http", url)
    assert {:ok, %{adapter: :vllm, running_requests: 2}} = EngineAdapter.poll(backend)
    assert_receive {:engine_read, "/metrics", ["Bearer private-test-key"]}

    assert {:ok, %{adapter: :vllm}} =
             EngineAdapter.poll(%{backend | auth: {:api_key, "proxy-test-key"}})

    assert_receive {:engine_read, "/metrics", []}
    assert_receive {:api_key_read, ["proxy-test-key"]}

    for {path, reason} <- [
          {"redirect", :redirect},
          {"unauthorized", :unauthorized},
          {"oversized", :too_large}
        ] do
      result = EngineAdapter.poll(%{backend | base_url: url <> "/" <> path})
      assert result == {:error, reason}
      refute inspect(result) =~ "private-test-key"
      refute inspect(result) =~ "secret-provider-error"
    end

    refute_receive {:engine_read, "/metrics", _}, 100

    assert {:ok, %{running_requests: 1, max_running_requests: 2, token_capacity: 8192}} =
             EngineAdapter.poll(%{
               backend
               | base_url: url <> "/slots-only",
                 telemetry: %{"enabled" => true, "adapter" => "llamacpp"}
             })
  end

  test "disabled polling is passive; enabled results reach the local cache in a coalesced owner batch",
       %{url: url} do
    backend = backend("engine-poller", url)
    Registry.put_backend(%{backend | telemetry: nil})
    send(EnginePoller, :tick)
    :sys.get_state(EnginePoller)
    refute_receive {:engine_read, _, _}, 100
    assert {:unknown, :disabled} = EngineCapacity.lookup(%{backend | telemetry: nil})

    Registry.put_backend(%{backend | lifecycle: :disabled})
    send(EnginePoller, :tick)
    :sys.get_state(EnginePoller)
    refute_receive {:engine_read, _, _}, 100

    Phoenix.PubSub.subscribe(Ixway.PubSub, EngineCapacity.topic())
    Registry.put_backend(backend)
    send(EnginePoller, :tick)
    assert_receive {:engine_read, "/metrics", _}, 5_000
    assert_receive {:engine_capacity, batch}, 5_000
    assert Enum.any?(batch, &(&1.id == backend.id))

    assert {:ok, %{queued_requests: 3, running_requests: 2, deployment_revision: "r1"}} =
             EngineCapacity.lookup(backend)
  end

  test "worker bounds include slow endpoints and timeout observations never read idle", %{
    url: url
  } do
    for index <- 1..8, do: Registry.put_backend(backend("bounded-#{index}", url <> "/slow"))
    send(EnginePoller, :tick)
    state = :sys.get_state(EnginePoller)
    assert map_size(state.tasks) == 4
    for _index <- 1..4, do: assert_receive({:engine_read, "/slow/metrics", _}, 5_000)
    refute_receive {:engine_read, "/slow/metrics", _}, 100

    EnginePoller.reset()
    Registry.restore(%{Registry.snapshot() | backends: %{}})

    timeout = %{
      backend("engine-timeout", url <> "/slow")
      | telemetry: %{"enabled" => true, "timeout_ms" => 50}
    }

    Registry.put_backend(timeout)
    send(EnginePoller, :tick)
    assert_receive {:engine_read, "/slow/metrics", _}, 5_000
    assert eventually(fn -> EngineCapacity.lookup(timeout) == {:unknown, :poll_failed} end)
    assert %{snapshot: %{running_requests: nil}} = EngineCapacity.status(timeout)
  end

  test "a fresh HTTP response cannot renew an old SGLang scheduler snapshot", %{url: url} do
    backend = %{
      backend("sglang-source-time", url <> "/sglang")
      | engine: :sglang,
        telemetry: %{"enabled" => true, "stale_ms" => 5_000}
    }

    assert {:ok, fields} = EngineAdapter.poll(backend)
    assert DateTime.diff(DateTime.utc_now(), fields.observed_at, :second) >= 60
    Registry.put_backend(backend)
    EngineCapacity.ingest_batch([EngineCapacity.envelope(backend, {:ok, fields}, {1, 1}, 1)])
    assert {:unknown, :stale} = EngineCapacity.lookup(backend)

    assert {:error, :missing_source_timestamp} =
             EngineAdapter.poll(%{backend | base_url: url <> "/sglang-missing"})
  end

  test "slow first endpoints cannot reclaim every slot ahead of never-polled endpoints", %{
    url: url
  } do
    for index <- 1..8 do
      configured = backend("fair-#{index}", url <> "/fair/#{index}")
      Registry.put_backend(%{configured | telemetry: %{"enabled" => true, "interval_ms" => 250}})
    end

    send(EnginePoller, :tick)

    first =
      for _ <- 1..4 do
        assert_receive {:fair_read, id, pid}, 5_000
        {id, pid}
      end

    # Model reads longer than their interval without relying on a sleep: all
    # four launched endpoints are due again by the time they return.
    :sys.replace_state(EnginePoller, fn state ->
      next =
        Map.new(state.next, fn {id, {fingerprint, _at}} ->
          {id, {fingerprint, System.monotonic_time(:millisecond) - 1}}
        end)

      %{state | next: next}
    end)

    for {_id, pid} <- first, do: send(pid, :release)

    second =
      for _ <- 1..4 do
        assert_receive {:fair_read, id, pid}, 5_000
        {id, pid}
      end

    assert MapSet.new(Enum.map(first ++ second, &elem(&1, 0))) ==
             MapSet.new(Enum.map(1..8, &to_string/1))

    assert map_size(:sys.get_state(EnginePoller).tasks) <= 4
    for {_id, pid} <- second, do: send(pid, :release)
  end

  test "disabling telemetry cancels an already-running passive read", %{url: url} do
    backend = backend("cancel-passive", url <> "/fair/cancel")
    Registry.put_backend(backend)
    send(EnginePoller, :tick)
    assert_receive {:fair_read, "cancel", _pid}, 5_000
    [task] = Map.values(:sys.get_state(EnginePoller).tasks)
    monitor = Process.monitor(task.pid)

    Registry.put_backend(%{backend | telemetry: nil})
    send(EnginePoller, :tick)
    assert_receive {:DOWN, ^monitor, :process, _worker, :killed}, 5_000
    assert map_size(:sys.get_state(EnginePoller).tasks) == 0
  end

  defp backend(id, url) do
    %Backend{
      id: id,
      engine: :vllm,
      dialect: :openai_chat,
      models: ["m"],
      base_url: url,
      auth: {:bearer, "private-test-key"},
      deployment_revision: "r1",
      telemetry: %{"enabled" => true, "interval_ms" => 30_000, "stale_ms" => 5_000}
    }
  end

  test "a forcibly killed coordinator does not leave HTTP workers beside its replacement", %{
    url: url
  } do
    Registry.put_backend(backend("restart-cleanup", url <> "/slow"))
    send(EnginePoller, :tick)
    assert_receive {:engine_read, "/slow/metrics", _}, 5_000
    state = :sys.get_state(EnginePoller)
    assert map_size(state.tasks) == 1
    [task] = Map.values(state.tasks)
    worker_monitor = Process.monitor(task.pid)
    coordinator = Process.whereis(EnginePoller)
    coordinator_monitor = Process.monitor(coordinator)

    Process.exit(coordinator, :kill)
    assert_receive {:DOWN, ^coordinator_monitor, :process, ^coordinator, :killed}, 5_000
    assert_receive {:DOWN, ^worker_monitor, :process, _worker, :killed}, 5_000

    assert eventually(fn ->
             replacement = Process.whereis(EnginePoller)
             is_pid(replacement) and replacement != coordinator
           end)
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      receive do
      after
        25 -> eventually(check, attempts - 1)
      end
    end
  end
end
