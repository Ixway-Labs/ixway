defmodule Ixway.Client.BatchesTest do
  use ExUnit.Case, async: true
  alias Ixway.Client.Batches

  test "submits, polls, reads disclosure and cancels using only the gateway key" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-ixway-key") == ["ixk_test"]

      case {conn.method, conn.request_path} do
        {"POST", "/v1/ixway/batches"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          assert Jason.decode!(body)["idempotency_key"] == "job-1"
          conn |> Plug.Conn.put_status(202) |> Req.Test.json(%{data: %{id: "batch-1"}})

        {"GET", "/v1/ixway/batches/batch-1"} ->
          Req.Test.json(conn, %{data: %{status: "completed"}})

        {"GET", "/v1/ixway/batches/batch-1/results/item-1"} ->
          Req.Test.json(conn, %{
            data: %{result: %{disclosure: %{"x-ixway-resolved-model" => "actual"}}}
          })

        {"POST", "/v1/ixway/batches/batch-1/cancel"} ->
          Req.Test.json(conn, %{data: %{status: "cancelled"}})
      end
    end)

    options = [req_options: [plug: {Req.Test, __MODULE__}]]

    assert {:ok, %{"id" => "batch-1"}} =
             Batches.submit(
               "https://ixway.example",
               "ixk_test",
               %{"idempotency_key" => "job-1"},
               options
             )

    assert {:ok, %{"status" => "completed"}} =
             Batches.fetch("https://ixway.example", "ixk_test", "batch-1", options)

    assert {:ok, %{"result" => %{"disclosure" => %{"x-ixway-resolved-model" => "actual"}}}} =
             Batches.result("https://ixway.example", "ixk_test", "batch-1", "item-1", options)

    assert {:ok, %{"status" => "cancelled"}} =
             Batches.cancel("https://ixway.example", "ixk_test", "batch-1", options)
  end

  test "never automatically retries failures and preserves Retry-After" do
    Req.Test.expect(__MODULE__, 1, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "60")
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{error: %{type: "queue_full"}})
    end)

    assert {:error, {:http, 429, "queue_full", "60"}} =
             Batches.submit("https://ixway.example", "ixk_test", %{},
               req_options: [plug: {Req.Test, __MODULE__}]
             )

    assert {:error, :invalid_endpoint} =
             Batches.fetch("https://user:secret@ixway.example", "ixk_test", "id")

    assert {:error, :model_key_required} = Batches.fetch("https://ixway.example", "", "id")
  end
end
