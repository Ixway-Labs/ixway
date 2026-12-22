defmodule Ixway.Observe.DurabilityClusterTest.Upstream do
  @moduledoc false
  import Plug.Conn
  def init(options), do: options

  def call(conn, owner) do
    {:ok, body, conn} = read_body(conn)

    if Jason.decode!(body)["stream"] do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      {:ok, conn} = chunk(conn, "data: " <> Jason.encode!(frame()) <> "\n\n")
      send(owner, {:stream_waiting, self()})

      receive do
        :finish ->
          {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
          conn

        :peer_halted ->
          conn
      after
        10_000 -> raise "fixture stream was not released"
      end
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{
          id: "durability",
          choices: [],
          usage: %{prompt_tokens: 1, completion_tokens: 1}
        })
      )
    end
  end

  defp frame,
    do: %{
      id: "durability",
      object: "chat.completion.chunk",
      model: "durability-fixture",
      choices: [%{index: 0, delta: %{content: "synthetic"}, finish_reason: "stop"}],
      usage: %{prompt_tokens: 12, completion_tokens: 4}
    }
end

defmodule Ixway.Observe.DurabilityClusterTest do
  use Ixway.DataCase, async: false
  alias Ecto.Adapters.SQL.Sandbox

  alias Ixway.{
    Drain,
    ManagementCluster,
    Observe,
    ObserveDurabilityFixtures,
    Repo,
    RuntimeLifecycle
  }

  alias Ixway.Gateway.Admission
  alias Ixway.Observe.Durability.Probe
  alias Ixway.Observe.DurabilityClusterTest.Upstream
  alias Ixway.Observe.Pipeline.Producer
  alias Ixway.Observe.{Progress, Writer}
  @moduletag :distributed
  @moduletag timeout: 120_000

  test "processor, ledger and capture failures settle processing but preserve distinct losses" do
    [processor, ledger, capture] = peers(3)

    bad = ObserveDurabilityFixtures.envelope(ingress_dialect: :not_a_dialect)
    assert :ok = rpc(processor, ObserveDurabilityFixtures, :emit_and_sync, [bad])
    assert {:error, proof} = rpc(processor, ObserveDurabilityFixtures, :closed_proof)
    assert proof["status"] in ["loss", "unconfirmed"]
    # Even CI databases with fsync disabled must never produce confirmation.
    if rpc(processor, ObserveDurabilityFixtures, :fence_available?) do
      assert proof["status"] == "loss"
      assert proof["dropped"] == 1
    end

    poison = ObserveDurabilityFixtures.envelope()

    with_constraint(ledger, "gateway_requests", "id", poison.request_ids.ours, fn ->
      assert :ok = rpc(ledger, ObserveDurabilityFixtures, :emit_and_sync, [poison])
      assert {:error, proof} = rpc(ledger, ObserveDurabilityFixtures, :closed_proof)

      if rpc(ledger, ObserveDurabilityFixtures, :fence_available?) do
        assert proof["status"] == "loss"
        assert proof["ledger"]["status"] == "missing"
        assert proof["ledger"]["confirmed"] == 0
      end
    end)

    uncaptured = ObserveDurabilityFixtures.envelope()

    with_constraint(
      capture,
      "raw_captures",
      "gateway_request_id",
      uncaptured.request_ids.ours,
      fn ->
        assert :ok = rpc(capture, ObserveDurabilityFixtures, :emit_and_sync, [uncaptured])
        assert {:error, proof} = rpc(capture, ObserveDurabilityFixtures, :closed_proof)

        if rpc(capture, ObserveDurabilityFixtures, :fence_available?) do
          assert proof["ledger"]["status"] == "confirmed"
          assert proof["usage_receipts"]["status"] == "confirmed"
          assert proof["raw_capture"]["status"] == "missing"
          assert proof["optional_storage"]["failure_events"] >= 1
        end
      end
    )
  end

  test "duplicates retain receipt coverage and later completions cannot satisfy a fixed earlier cohort" do
    [peer] = peers(1)
    first = ObserveDurabilityFixtures.envelope()
    for _ <- 1..2, do: assert(:ok = rpc(peer, ObserveDurabilityFixtures, :emit_and_sync, [first]))
    assert_fenced(peer, rpc(peer, ObserveDurabilityFixtures, :closed_proof), 2)

    assert %{rows: [[1, 1]]} =
             rpc(peer, Repo, :query!, [
               "SELECT (SELECT count(*) FROM gateway_requests),(SELECT count(*) FROM usage_receipts)",
               []
             ])

    earlier = rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    assert {:ok, checkpoint} = rpc(peer, GenServer, :call, [Writer, :durability_checkpoint])
    assert :ok = rpc(peer, Observe, :emit, [ObserveDurabilityFixtures.envelope()])
    wait_settled(peer, checkpoint.target)
    assert rpc(peer, Progress, :settled) == checkpoint.target

    assert {:error, %{"reason" => "cohort_changed"}} =
             rpc(peer, GenServer, :call, [Writer, {:durability_status, checkpoint}])

    assert :ok = rpc(peer, Writer, :commit, [[earlier]])
    assert_fenced(peer, rpc(peer, ObserveDurabilityFixtures, :closed_proof), 4)

    rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    pending = Task.async(fn -> rpc(peer, Observe, :durable_sync, [5000]) end)
    assert Task.yield(pending, 20) == nil
    :ok = rpc(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Writer])
    {:ok, _} = rpc(peer, Supervisor, :restart_child, [Ixway.Supervisor, Writer])
    assert {:error, %{"status" => "unconfirmed"}} = Task.await(pending)

    # Erasing counters and restarting the writer must retain uncertainty,
    # including when the new counters misleadingly read zero.
    :ok = rpc(peer, ObserveDurabilityFixtures, :reset_counters)

    assert {:error, %{"reason" => "pipeline_changed"}} =
             rpc(peer, ObserveDurabilityFixtures, :closed_proof)

    :ok = rpc(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Writer])
    {:ok, _} = rpc(peer, Supervisor, :restart_child, [Ixway.Supervisor, Writer])

    assert {:error, %{"status" => "unconfirmed"}} =
             rpc(peer, ObserveDurabilityFixtures, :closed_proof)

    :ok = rpc(peer, Supervisor, :terminate_child, [Ixway.Supervisor, Repo])

    try do
      assert {:error, %{"status" => "unconfirmed"}} = rpc(peer, Observe, :durable_sync, [50])
    after
      {:ok, _} = rpc(peer, Supervisor, :restart_child, [Ixway.Supervisor, Repo])
    end
  end

  test "a failed capture witness preserves uncertainty while an unrequested capture is skipped" do
    [peer] = peers(1)
    settlement = rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    assert :ok = rpc(peer, Writer, :commit, [[settlement]])
    assert :ok = rpc(peer, Observe, :sync)
    [plan] = rpc(peer, Probe, :plan, [[settlement]])
    assert plan.capture
    assert plan.receipt

    rpc(peer, Repo, :query!, [
      "ALTER TABLE raw_captures RENAME TO fixture_unavailable_captures",
      []
    ])

    try do
      assert {:error, :sql_query_failed} = rpc(peer, Probe, :batch, [[plan]])

      ledger_only = rpc(peer, Probe, :batch, [[%{plan | capture: false}]])

      if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
        assert {:ok, %{ledger: 1, receipts: 1, captures_expected: 0}} = ledger_only
      else
        assert ledger_only == {:error, :sql_posture_unverified}
      end
    after
      rpc(peer, Repo, :query!, [
        "ALTER TABLE fixture_unavailable_captures RENAME TO raw_captures",
        []
      ])
    end
  end

  test "SQL pressure can cancel a capture witness without confirming it" do
    [peer] = peers(1)
    settlement = rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    assert :ok = rpc(peer, Writer, :commit, [[settlement]])
    assert :ok = rpc(peer, Observe, :sync)
    [plan] = rpc(peer, Probe, :plan, [[settlement]])
    assert plan.capture

    options = rpc(peer, Repo, :config)

    locker =
      start_supervised!(
        {Postgrex, Keyword.take(options, [:hostname, :port, :username, :password, :database])}
      )

    assert {:ok, :checked} =
             Postgrex.transaction(locker, fn connection ->
               Postgrex.query!(connection, "LOCK TABLE raw_captures IN ACCESS EXCLUSIVE MODE", [])

               assert {:error, :sql_query_canceled} =
                        rpc(peer, ObserveDurabilityFixtures, :probe_with_statement_timeout, [
                          [plan]
                        ])

               {:ok, _} = Postgrex.query(connection, "SELECT 1", [])
               :checked
             end)

    if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
      assert {:ok, %{ledger: 1, receipts: 1, captures: 1}} = rpc(peer, Probe, :batch, [[plan]])
    end
  end

  test "pool saturation refuses a witness and the sibling fences its own cohort" do
    [peer, sibling] = peers(2)
    settlement = rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    assert :ok = rpc(peer, Writer, :commit, [[settlement]])
    [plan] = rpc(peer, Probe, :plan, [[settlement]])

    assert :ok =
             rpc(sibling, ObserveDurabilityFixtures, :emit_and_sync, [
               ObserveDurabilityFixtures.envelope()
             ])

    assert {:error, :sql_checkout_timeout} =
             rpc(peer, ObserveDurabilityFixtures, :probe_with_checkout_pressure, [[plan]])

    assert_fenced(sibling, rpc(sibling, ObserveDurabilityFixtures, :closed_proof), 1)

    if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
      assert {:ok, %{ledger: 1, receipts: 1}} = rpc(peer, Probe, :batch, [[plan]])
    end
  end

  test "a post-write witness failure remains unknown after healthy batches" do
    [peer, sibling] = peers(2)
    first = ObserveDurabilityFixtures.envelope()
    denied = ObserveDurabilityFixtures.envelope()
    last = ObserveDurabilityFixtures.envelope()
    other = ObserveDurabilityFixtures.envelope()

    assert :ok = rpc(peer, ObserveDurabilityFixtures, :emit_and_sync, [first])
    assert :ok = rpc(peer, ObserveDurabilityFixtures, :emit_with_receipt_read_denied, [denied])
    assert :ok = rpc(peer, ObserveDurabilityFixtures, :emit_and_sync, [last])
    assert :ok = rpc(sibling, ObserveDurabilityFixtures, :emit_and_sync, [other])

    assert %{rows: [[1, 1]]} =
             rpc(peer, Repo, :query!, [
               "SELECT (SELECT count(*) FROM gateway_requests WHERE id=$1::text::uuid), " <>
                 "(SELECT count(*) FROM usage_receipts WHERE id=$1::text::uuid)",
               [denied.request_ids.ours]
             ])

    assert_fenced(sibling, rpc(sibling, ObserveDurabilityFixtures, :closed_proof), 1)
    assert {:error, proof} = rpc(peer, ObserveDurabilityFixtures, :closed_proof)
    assert proof["status"] == "unconfirmed"
    assert proof["ledger"]["expected"] == nil
    assert proof["usage_receipts"]["expected"] == nil

    if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
      assert proof["reason"] == "sql_query_failed"
      assert proof["accepted_high_water_mark"] == 3
      assert proof["wal_flushed"] == true
      assert proof["ledger"]["confirmed"] == 2
      assert proof["usage_receipts"]["confirmed"] == 2
    end
  end

  test "a temporarily missing telemetry consumer cannot hide an emitted observation" do
    [peer] = peers(1)
    handler = Producer.telemetry_handler_id()
    assert :ok = rpc(peer, :telemetry, :detach, [handler])
    assert :ok = rpc(peer, Observe, :emit, [ObserveDurabilityFixtures.envelope()])
    assert rpc(peer, Progress, :emitted) == 1
    assert rpc(peer, Progress, :accepted) == 0

    assert {:error, %{"reason" => "emission_gap"}} =
             rpc(peer, ObserveDurabilityFixtures, :closed_proof)
  end

  test "a real HTTP stream keeps drain pending until expected SQL coverage and WAL are confirmed" do
    [peer, sibling] = peers(2)

    upstream =
      start_supervised!({Bandit, plug: {Upstream, self()}, ip: :loopback, port: 0})

    {:ok, {_, port}} = ThousandIsland.listener_info(upstream)
    url = "http://127.0.0.1:#{port}"
    {gateway, token} = rpc(peer, ObserveDurabilityFixtures, :endpoint, [url])
    {other, sibling_token} = rpc(sibling, ObserveDurabilityFixtures, :endpoint, [url])
    task = Task.async(fn -> request(gateway, token, true) end)
    stream = await_stream(task)

    try do
      assert rpc(peer, Admission, :in_flight) == 1
      status = rpc(peer, RuntimeLifecycle, :status)

      command = %{
        "operation_id" => Ecto.UUID.generate(),
        "node_instance" => status["node_instance"],
        "deadline_ms" => System.system_time(:millisecond) + 9000
      }

      assert {:ok, _} = rpc(peer, RuntimeLifecycle, :begin, [command])
      assert rpc(peer, Drain, :admission_closed?)
      assert rpc(peer, RuntimeLifecycle, :status)["phase"] == "draining"
      assert Task.yield(task, 0) == nil
      assert {:ok, %{status: 200}} = request(other, sibling_token, false)
      assert {:ok, %{status: 503}} = request(gateway, token, false)
      send(stream, :finish)
      assert {:ok, %{status: 200} = response} = Task.await(task, 10_000)
      assert response.body =~ "data: [DONE]"
      proof = finished(peer)
      assert proof["processing_complete"]

      if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
        assert proof["complete"]
        assert proof["durability"]["ledger"]["confirmed"] == 1
        assert proof["durability"]["usage_receipts"]["confirmed"] == 1
        assert proof["durability"]["raw_capture"]["confirmed"] == 1
      else
        refute proof["complete"]
        assert proof["durability"]["reason"] == "sql_fence_unavailable"
      end
    after
      send(stream, :finish)
      Task.shutdown(task)
    end
  end

  test "a complete HTTP response can be absent after abrupt VM loss despite a healthy new epoch" do
    [template] = peers(1)
    peer = ManagementCluster.replacement!(template)
    rpc(peer, ObserveDurabilityFixtures, :enable_receipts)
    upstream = start_supervised!({Bandit, plug: {Upstream, self()}, ip: :loopback, port: 0})
    {:ok, {_, port}} = ThousandIsland.listener_info(upstream)
    url = "http://127.0.0.1:#{port}"
    {gateway, token} = rpc(peer, ObserveDurabilityFixtures, :endpoint, [url])

    # Latch observation, not the relay: make the response-before-persistence
    # boundary deterministic rather than racing Writer against a sleep.
    producer = rpc(peer, Producer, :identity)
    assert :ok = :sys.suspend(producer)
    session = Ecto.UUID.generate()
    completed = Task.async(fn -> request(gateway, token, true, session) end)
    first = await_stream(completed)
    send(first, :finish)
    assert {:ok, %{status: 200} = response} = Task.await(completed, 10_000)
    assert response.body =~ "data: [DONE]"
    assert response.body =~ ~s("prompt_tokens":12)
    [request_id] = Req.Response.get_header(response, "x-ixway-request-id")
    assert rpc(peer, Progress, :emitted) == 1
    assert rpc(peer, Progress, :settled) == 0

    # Start the next stream, then halt the VM without running Drain/terminate.
    held = Task.async(fn -> request(gateway, token, true) end)
    stream = await_stream(held)

    try do
      ref = Process.monitor({Ixway.Supervisor, peer})
      :erpc.cast(peer, :erlang, :halt, [])
      assert_receive {:DOWN, ^ref, :process, {Ixway.Supervisor, ^peer}, _}, 10_000
      assert {:error, %Req.TransportError{reason: reason}} = Task.await(held, 10_000)
      assert reason in [:closed, :econnreset]
    after
      send(stream, :peer_halted)
    end

    replacement = ManagementCluster.replacement!(template)
    rpc(replacement, ObserveDurabilityFixtures, :enable_receipts)
    {recovered, recovered_token} = rpc(replacement, ObserveDurabilityFixtures, :endpoint, [url])
    assert {:ok, %{status: 200}} = request(recovered, recovered_token, false)
    assert :ok = rpc(replacement, Observe, :sync)
    assert_fenced(replacement, rpc(replacement, ObserveDurabilityFixtures, :closed_proof), 1)

    # A current-epoch fence and clean stored chain cannot recover an ID that
    # was acknowledged only in the crashed VM's volatile observation queue.
    assert %{rows: [[0, 0]]} =
             rpc(replacement, Repo, :query!, [
               "SELECT (SELECT count(*) FROM gateway_requests WHERE id=$1::text::uuid AND session_id=$2), " <>
                 "(SELECT count(*) FROM usage_receipts WHERE id=$1::text::uuid)",
               [request_id, session]
             ])

    assert %{ok?: true, rows: 1, findings: [], unverifiable: []} =
             rpc(replacement, Ixway.Observe.Chain, :verify)
  end

  test "an owned-database outage retains the batch and a retry confirms receipt custody" do
    [peer] = peers(1)
    database = rpc(peer, Application, :fetch_env!, [:ixway, Repo])[:database]
    assert String.starts_with?(database, System.fetch_env!("MIX_TEST_DATABASE_PREFIX") <> "mgmt_")
    assert Regex.match?(~r/^[a-z0-9_]+$/, database)
    settlement = rpc(peer, ObserveDurabilityFixtures, :hold_earlier)
    writer = rpc(peer, Process, :whereis, [Writer])

    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("ALTER DATABASE \"#{database}\" ALLOW_CONNECTIONS false")

      Repo.query!("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=$1", [
        database
      ])
    end)

    try do
      assert {:error, reason} = rpc(peer, Writer, :commit, [[settlement], 10_000])
      assert reason in [:db_unavailable, :pool_busy]
      assert rpc(peer, Progress, :settled) == 0
      assert rpc(peer, Process, :whereis, [Writer]) == writer

      assert {:error, %{"status" => "unconfirmed"}} =
               rpc(peer, ObserveDurabilityFixtures, :closed_proof, [50])
    after
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("ALTER DATABASE \"#{database}\" ALLOW_CONNECTIONS true")
      end)
    end

    wait_database(peer)
    assert :ok = rpc(peer, Writer, :commit, [[settlement]])
    assert :ok = rpc(peer, Observe, :sync)
    assert_fenced(peer, rpc(peer, ObserveDurabilityFixtures, :closed_proof), 1)
  end

  defp peers(count) do
    peers = ManagementCluster.start!(count)
    for peer <- peers, do: rpc(peer, ObserveDurabilityFixtures, :enable_receipts)
    peers
  end

  defp wait_database(peer, retries \\ 100)
  defp wait_database(_peer, 0), do: flunk("owned database did not reconnect")

  defp wait_database(peer, retries) do
    case rpc(peer, Repo, :query, ["SELECT 1", [], [timeout: 100]]) do
      {:ok, _} ->
        :ok

      _ ->
        Process.sleep(50)
        wait_database(peer, retries - 1)
    end
  end

  # A fresh peer's first request can take more than a second to reach the
  # upstream on a loaded runner. Wait for the stream or its HTTP result.
  defp await_stream(%Task{ref: ref}) do
    receive do
      {:stream_waiting, stream} ->
        stream

      {^ref, {:ok, response}} ->
        flunk("request ended before streaming: #{response.status} #{inspect(response.body)}")

      {^ref, {:error, error}} ->
        flunk("request failed before streaming: #{Exception.message(error)}")
    end
  end

  defp request(port, token, stream, session \\ Ecto.UUID.generate()),
    do:
      Req.post("http://127.0.0.1:#{port}/v1/chat/completions",
        headers: [{"authorization", "Bearer " <> token}, {"x-ixway-session-id", session}],
        json: %{
          model: "durability-fixture",
          messages: [%{role: "user", content: "synthetic durability qualification"}],
          stream: stream,
          max_tokens: 8
        },
        retry: false
      )

  defp with_constraint(peer, table, column, id, fun) do
    name = "durability_fixture_reject"

    rpc(peer, Repo, :query!, [
      "ALTER TABLE #{table} ADD CONSTRAINT #{name} CHECK (#{column} <> '#{id}'::uuid) NOT VALID",
      []
    ])

    try do
      fun.()
    after
      rpc(peer, Repo, :query!, ["ALTER TABLE #{table} DROP CONSTRAINT #{name}", []])
    end
  end

  defp assert_fenced(peer, result, target) do
    if rpc(peer, ObserveDurabilityFixtures, :fence_available?) do
      assert {:ok, proof} = result
      assert proof["ledger"]["confirmed"] == target
      assert proof["usage_receipts"]["confirmed"] == target
      assert proof["raw_capture"]["confirmed"] == target
    else
      assert {:error, %{"reason" => "sql_fence_unavailable"}} = result
    end
  end

  defp finished(peer, retries \\ 150)
  defp finished(peer, 0), do: rpc(peer, RuntimeLifecycle, :durability_status)

  defp finished(peer, retries) do
    case rpc(peer, RuntimeLifecycle, :durability_status) do
      %{"phase" => "draining"} ->
        Process.sleep(20)
        finished(peer, retries - 1)

      proof ->
        proof
    end
  end

  defp rpc(peer, module, function, args \\ []),
    do: :erpc.call(peer, module, function, args, 15_000)

  defp wait_settled(peer, target, retries \\ 100)
  defp wait_settled(_peer, _target, 0), do: flunk("later envelope did not settle")

  defp wait_settled(peer, target, retries) do
    if rpc(peer, Progress, :settled) < target do
      Process.sleep(10)
      wait_settled(peer, target, retries - 1)
    end
  end
end
