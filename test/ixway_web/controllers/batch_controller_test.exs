defmodule IxwayWeb.BatchControllerTest do
  use IxwayWeb.ConnCase, async: false
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.{Settings, SettingsCache}

  setup do
    Settings.put("routing.batches_enabled", true)

    {:ok, key, token} =
      Keys.create_key(%{name: "batch-api-#{System.unique_integer([:positive])}"})

    on_exit(fn -> SettingsCache.delete("routing.batches_enabled") end)
    %{key: key, token: token}
  end

  test "collection preferences and queue status are published through HTTP", %{token: token} do
    conn = build_conn() |> put_req_header("x-ixway-key", token)

    payload = %{
      idempotency_key: "collect",
      name: "Daily summary job",
      queue: %{min_items: 4, max_wait_seconds: 30},
      requests: [
        %{custom_id: "one", path: "/v1/messages", body: %{model: "local", max_tokens: 10}}
      ]
    }

    assert %{
             "data" => %{
               "id" => id,
               "name" => "Daily summary job",
               "queue" => %{
                 "policy" => %{"min_items" => 4},
                 "collect_until" => deadline,
                 "released_at" => nil
               }
             }
           } =
             conn |> post("/v1/ixway/batches", payload) |> json_response(202)

    assert {:ok, _, _} = DateTime.from_iso8601(deadline)

    assert %{"data" => %{"id" => ^id}} =
             conn |> post("/v1/ixway/batches", payload) |> json_response(202)

    assert conn
           |> post("/v1/ixway/batches", %{payload | name: "Changed name"})
           |> json_response(409)

    changed = put_in(payload, [:queue, :min_items], 5)
    assert conn |> post("/v1/ixway/batches", changed) |> json_response(409)
  end

  test "the endpoint yields submission, status, result and cancel to the key-scoped API", %{
    token: token
  } do
    conn = build_conn() |> put_req_header("x-ixway-key", token)

    submitted =
      post(conn, "/v1/ixway/batches", %{
        idempotency_key: "api-one",
        requests: [
          %{
            custom_id: "one",
            path: "/v1/messages",
            body: %{model: "test", max_tokens: 10, messages: [%{role: "user", content: "hello"}]}
          }
        ]
      })

    %{"data" => %{"id" => id}} = json_response(submitted, 202)

    assert %{"data" => %{"status" => "in_progress"}} =
             conn |> get("/v1/ixway/batches/#{id}") |> json_response(200)

    assert %{"data" => %{"state" => "pending"}} =
             conn |> get("/v1/ixway/batches/#{id}/results/one") |> json_response(200)

    assert %{"data" => %{"status" => "cancelled"}} =
             conn |> post("/v1/ixway/batches/#{id}/cancel", %{}) |> json_response(200)

    assert build_conn() |> get("/v1/ixway/batches/#{id}") |> json_response(401)
  end
end
