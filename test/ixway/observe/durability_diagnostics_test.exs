defmodule Ixway.Observe.DurabilityDiagnosticsTest do
  use Ixway.DataCase, async: false
  import ExUnit.CaptureLog

  alias Ixway.Observe.Durability.Probe
  alias Ixway.Observe.{Settlement, Writer}
  alias Ixway.ObserveDurabilityFixtures

  @budget_ms Application.compile_env!(:ixway, [Probe, :timeout_ms])

  test "durability refuses invalid deadlines and an outer transaction even without a write" do
    for timeout <- [nil, 0, -1, 120_001] do
      assert {:error, %{"status" => "unconfirmed", "reason" => "invalid_timeout"}} =
               Writer.durable_sync(timeout)
    end

    assert {:ok, {:error, %{"status" => "unconfirmed", "reason" => "outer_transaction"}}} =
             Repo.transaction(fn -> Writer.durable_sync(1000) end)
  end

  test "a missing ledger across multiple probe chunks cannot confirm captures or receipts" do
    [template] =
      ObserveDurabilityFixtures.envelope() |> Settlement.prepare() |> then(&Probe.plan([&1]))

    # The first chunk can use the ledger-only query. The last row requires
    # a capture as well. All keys are fresh and absent from the ledger.
    plans =
      for i <- 1..201 do
        %{template | key: Ecto.UUID.bingenerate(), receipt: true, capture: i == 201}
      end

    capture_log(fn ->
      if ObserveDurabilityFixtures.fence_available?() do
        assert {:ok, facts} = Probe.batch(plans)
        assert facts.ledger == 0
        assert facts.receipts_expected == 201
        assert facts.receipts == 0
        assert facts.captures_expected == 1
        assert facts.captures == 0
        assert is_integer(facts.lsn) and facts.lsn > 0
        assert {_, _, _} = facts.database

        deadline = System.monotonic_time(:millisecond) + 10_000
        assert :ok = Probe.flush(facts.database, 0, deadline)
        assert {:error, :database_changed} = Probe.flush({"other", "db", "timeline"}, 0, deadline)
      else
        assert {:error, :sql_posture_unverified} = Probe.batch(plans)

        assert {:error, :sql_fence_unavailable} =
                 Probe.flush(nil, 0, System.monotonic_time(:millisecond) + 10_000)
      end
    end)
  end

  test "a transaction with its own write cannot confirm durability, even for an earlier WAL position" do
    Repo.query!("CREATE TEMP TABLE own_write (value int) ON COMMIT DROP")
    deadline = System.monotonic_time(:millisecond)

    capture_log(fn ->
      assert {:error, :wal_timeout} = Probe.flush(nil, 0, deadline)
      assert {:error, :sql_fence_unavailable} = Probe.flush(nil, 0, deadline + 10_000)
      assert {:error, :sql_plan_unavailable} = Probe.batch(Probe.plan([%{}]))
    end)
  end

  test "a real SQL failure emits one bounded diagnostic without SQL or request data" do
    envelope = ObserveDurabilityFixtures.envelope()
    [plan] = Probe.plan([Settlement.prepare(envelope)])
    epoch = Ecto.UUID.generate()

    log =
      capture_log(fn ->
        Repo.query!("SET LOCAL search_path = pg_temp")

        for _ <- 1..2 do
          assert {:error, :sql_query_failed} =
                   Probe.batch([plan], %{coverage_epoch: epoch, batch_size: 1})
        end
      end)

    assert [_prefix, json] = String.split(log, "IXWAY_DURABILITY_WITNESS ")
    assert {:ok, event} = Jason.decode(String.trim(json))

    assert %{
             "coverage_epoch" => ^epoch,
             "batch_size" => 1,
             "chunk_size" => 1,
             "phase" => "query",
             "reason" => "sql_query_failed",
             "sqlstate" => "42P01",
             "budget_ms" => @budget_ms,
             "suppressed" => 0
           } = event

    assert is_integer(event["elapsed_us"])
    assert is_integer(event["query_us"])
    refute Map.has_key?(event, "query")
    refute log =~ envelope.request_ids.ours
    refute log =~ "gateway_requests"
  end

  test "a probe read slower than the production budget keeps the shared sandbox connection" do
    envelope = ObserveDurabilityFixtures.envelope()
    [plan] = Probe.plan([Settlement.prepare(envelope)])

    # Unqualified relations resolve to temporary ones first. This view shadows
    # the catalog the probe's environment always reads, so the real probe query
    # runs past the 250ms production budget.
    Repo.query!("""
    CREATE TEMP VIEW pg_database AS
    SELECT d.* FROM pg_catalog.pg_database d CROSS JOIN pg_sleep(0.3)
    """)

    # The Writer runs probes as an allowed process on the test's connection. A
    # DBConnection timeout there would disconnect it from its sandbox owner.
    probe = Task.async(fn -> Probe.batch([plan], %{batch_size: 1}) end)
    # The read completes. Creating the view is this transaction's own write, so
    # the probe then refuses confirmation instead of reporting a lost connection.
    capture_log(fn -> assert {:error, :sql_posture_unverified} = Task.await(probe, 30_000) end)
    assert %{rows: [[1]]} = Repo.query!("SELECT 1")
  end
end
