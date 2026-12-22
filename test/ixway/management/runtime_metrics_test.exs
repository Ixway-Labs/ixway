defmodule Ixway.Management.RuntimeMetricsTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.ManagementFixtures
  alias Ixway.Management.Contract
  alias Ixway.{RuntimeLifecycle, RuntimeMetrics}

  test "fresh metrics require runtime scope and this installation; missing data is a 503", %{
    conn: conn
  } do
    f = bound_fixture()
    read = assertion(f, %{"scope" => ["runtime:read"]})
    path = "/internal/management/v1/runtime/metrics"

    assert conn
           |> put_req_header("authorization", "Bearer " <> assertion(f))
           |> get(path)
           |> json_response(401)

    assert conn
           |> put_req_header("authorization", "Bearer " <> read)
           |> get(path)
           |> json_response(503)

    {:ok, clock} = Agent.start_link(fn -> 0 end)
    now = System.system_time(:millisecond)

    start_supervised!(
      {RuntimeMetrics,
       [
         enabled: true,
         cpu_budget_millis: 250,
         memory_budget_bytes: 1_073_741_824,
         profile_id: "small-v1",
         interval_ms: 3_600_000,
         wall: fn -> now + Agent.get(clock, & &1) end,
         monotonic: fn -> Agent.get(clock, & &1) end,
         probe: fn ->
           {:ok,
            %{
              cpu_usec: 1_000_000 + Agent.get(clock, & &1) * 100,
              memory_bytes: 1000,
              streams: 1,
              run_queue: 0,
              observation_backlog: 0,
              job_backlog: 0
            }}
         end
       ]}
    )

    assert {:error, _} = RuntimeMetrics.status()
    Agent.update(clock, fn _ -> 30_000 end)
    send(RuntimeMetrics, :sample)
    assert {:ok, _} = RuntimeMetrics.status()

    result =
      conn
      |> put_req_header("authorization", "Bearer " <> read)
      |> get(path)
      |> json_response(200)

    assert result["installation_id"] == f.id
    assert result["node_instance"] == RuntimeLifecycle.status()["node_instance"]
    assert {:ok, _} = JSV.validate(result, JSV.build!(Contract.schema("runtime_metrics")))

    wrong =
      assertion(f, %{
        "scope" => ["runtime:read"],
        "aud" => "urn:ixway:installation:" <> Ecto.UUID.generate()
      })

    assert conn
           |> put_req_header("authorization", "Bearer " <> wrong)
           |> get(path)
           |> json_response(401)

    assert conn
           |> put_req_header("authorization", "Bearer " <> read)
           |> get(path)
           |> get_resp_header("cache-control") == ["no-store"]
  end

  test "scoped diagnostics discover v2 and expose only fresh boot and database samples", %{
    conn: conn
  } do
    f = bound_fixture()
    path = "/internal/management/v2/runtime/metrics"
    now = System.system_time(:millisecond)
    {:ok, clock} = Agent.start_link(fn -> now end)
    read = assertion(f, %{"scope" => ["runtime:read"]})
    base = put_req_header(conn, "authorization", "Bearer " <> read)

    discovery =
      conn
      |> put_req_header("authorization", "Bearer " <> assertion(f))
      |> get("/internal/management/v1/capabilities")
      |> json_response(200)

    assert discovery["capabilities"]["runtime_metrics"] == 1
    assert discovery["capabilities"]["scoped_runtime_metrics"] == 2
    assert base |> get(path) |> json_response(503)

    now_seconds = System.system_time(:second)

    for claims <- [
          %{"scope" => ["runtime:write"]},
          %{
            "scope" => ["runtime:read"],
            "iat" => now_seconds - 3,
            "nbf" => now_seconds - 3,
            "exp" => now_seconds - 1
          },
          %{"scope" => ["runtime:read"], "generation" => 42}
        ] do
      assert conn
             |> put_req_header("authorization", "Bearer " <> assertion(f, claims))
             |> get(path)
             |> json_response(401)
    end

    start_supervised!(
      {RuntimeMetrics,
       [
         enabled: true,
         cpu_budget_millis: 250,
         memory_budget_bytes: 1_073_741_824,
         profile_id: "scoped-v2",
         interval_ms: 3_600_000,
         wall: fn -> Agent.get(clock, & &1) end,
         probe: fn -> {:ok, %{streams: 0, observation_backlog: 2, run_queue: 1}} end
       ]}
    )

    assert {:ok, _} = RuntimeMetrics.scoped_status()
    response = get(base, path)
    assert get_resp_header(response, "cache-control") == ["no-store"]
    frame = json_response(response, 200)
    assert frame["installation_id"] == f.id
    assert frame["boot"]["node_instance"] == RuntimeLifecycle.status()["node_instance"]
    assert frame["boot"]["streams"] == 0
    assert frame["boot"]["cpu_permille"] == nil
    assert frame["boot"]["window_ms"] == nil
    assert frame["database"] == nil
    assert frame["tenant"] == nil
    assert {:ok, _} = JSV.validate(frame, JSV.build!(Contract.schema("scoped_runtime_metrics")))

    assert base |> get(path, %{"tenant_id" => Ecto.UUID.generate()}) |> json_response(422)
    assert base |> get("/internal/management/v1/runtime/metrics") |> json_response(503)
    Agent.update(clock, &(&1 + 45_001))
    assert base |> get(path) |> json_response(503)
  end

  test "live SQL samples identify the installation database even without Linux cgroups" do
    assert {:ok, before} = RuntimeMetrics.probe()
    assert {:ok, after_sample} = RuntimeMetrics.probe()
    assert <<_::512>> = before.database_instance
    assert before.database_instance == after_sample.database_instance
    assert is_integer(after_sample.job_backlog) and after_sample.job_backlog >= 0
    assert after_sample.beam_process_count > 0
    assert after_sample.beam_memory_bytes > 0
  end
end
