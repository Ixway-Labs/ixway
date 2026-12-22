defmodule Ixway.Management.RuntimeTest do
  use IxwayWeb.ConnCase, async: false
  import Ixway.ManagementFixtures
  alias Ixway.{Drain, Repo, RuntimeLifecycle}
  alias Ixway.Management.{Canonical, Contract, Runtime}

  setup do
    :ok = Supervisor.terminate_child(Ixway.Supervisor, RuntimeLifecycle)
    Drain.reset()
    tasks = start_supervised!({Task.Supervisor, []})
    parent = self()

    start_supervised!(
      {RuntimeLifecycle,
       [
         tasks: tasks,
         max_budget_ms: 10_000,
         pause_jobs: fn -> :ok end,
         jobs: fn -> %{paused: true, running: 0} end,
         in_flight: fn -> 0 end,
         usage_policy: fn _ -> :ok end,
         flush: fn _ ->
           send(parent, {:physical_transaction, Repo.in_transaction?()})
           :ok
         end
       ]}
    )

    on_exit(fn ->
      Drain.reset()
      {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, RuntimeLifecycle)
    end)

    %{fixture: bound_fixture()}
  end

  test "lifecycle read and write have independent scopes and versioned shapes", %{
    conn: conn,
    fixture: f
  } do
    assert conn
           |> put_req_header("authorization", "Bearer " <> assertion(f))
           |> get("/internal/management/v1/runtime")
           |> json_response(401)

    read = assertion(f, %{"scope" => ["runtime:read"]})

    status =
      conn
      |> put_req_header("authorization", "Bearer " <> read)
      |> get("/internal/management/v1/runtime")
      |> json_response(200)

    assert status["phase"] == "idle"
    valid!("runtime_status", status)

    proof_conn =
      conn
      |> put_req_header("authorization", "Bearer " <> read)
      |> get("/internal/management/v1/runtime/durability")

    proof = json_response(proof_conn, 200)
    valid!("runtime_durability", proof)
    assert proof["durability"] == nil
    assert proof["node_instance"] == status["node_instance"]
    assert get_resp_header(proof_conn, "cache-control") == ["no-store"]

    assert conn
           |> put_req_header("authorization", "Bearer " <> assertion(f))
           |> get("/internal/management/v1/runtime/durability")
           |> json_response(401)

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "node_instance" => status["node_instance"],
      "deadline_ms" => System.system_time(:millisecond) + 5000
    }

    valid!("runtime_drain_request", payload)

    assert conn
           |> put_req_header("authorization", "Bearer " <> read)
           |> post("/internal/management/v1/runtime/drain", payload)
           |> json_response(401)

    token = write(f, payload)

    result =
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/internal/management/v1/runtime/drain", payload)
      |> json_response(200)

    valid!("runtime_drain_result", result)
    assert result["status"] == "committed"
    assert result["node_instance"] == status["node_instance"]
    assert_receive {:physical_transaction, false}

    repeated =
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/internal/management/v1/runtime/drain", payload)
      |> json_response(200)

    assert repeated == result
    refute_receive {:physical_transaction, _}, 20

    [[1]] =
      Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='runtime.drain'").rows

    changed = %{payload | "deadline_ms" => payload["deadline_ms"] + 1}

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> write(f, changed))
      |> post("/internal/management/v1/runtime/drain", changed)
      |> json_response(409)

    assert response["error"]["details"]["reason"] == "idempotency_conflict"
  end

  test "a sibling boot and unsigned/changed bytes cannot close this node", %{
    conn: conn,
    fixture: f
  } do
    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "node_instance" => Ecto.UUID.generate(),
      "deadline_ms" => System.system_time(:millisecond) + 5000
    }

    response =
      conn
      |> put_req_header("authorization", "Bearer " <> write(f, payload))
      |> post("/internal/management/v1/runtime/drain", payload)
      |> json_response(409)

    assert response["error"]["details"]["reason"] == "wrong_node_instance"
    refute Drain.admission_closed?()

    [[0]] =
      Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='runtime.drain'").rows

    changed = %{payload | "node_instance" => RuntimeLifecycle.status()["node_instance"]}

    assert conn
           |> put_req_header("authorization", "Bearer " <> write(f, payload))
           |> post("/internal/management/v1/runtime/drain", changed)
           |> json_response(401)

    refute Drain.admission_closed?()
  end

  defp write(f, payload),
    do:
      assertion(f, %{
        "scope" => ["runtime:write"],
        "operation" => "runtime.drain",
        "jti" => payload["operation_id"],
        "request_sha256" => Canonical.digest(payload) |> Base.encode16(case: :lower)
      })

  test "an enclosing rollback cannot erase intent after a node effect", %{fixture: f} do
    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "node_instance" => RuntimeLifecycle.status()["node_instance"],
      "deadline_ms" => System.system_time(:millisecond) + 5000
    }

    token = write(f, payload)

    assert {:error, :rolled_back} =
             Repo.transact(fn ->
               assert {:error, :outer_transaction} =
                        Runtime.drain(token, payload)

               {:error, :rolled_back}
             end)

    refute Drain.admission_closed?()

    [[0]] =
      Repo.query!("SELECT count(*) FROM management_receipts WHERE kind='runtime.drain'").rows
  end

  defp valid!(name, value),
    do: assert(match?({:ok, _}, JSV.validate(value, JSV.build!(Contract.schema(name)))))
end
