defmodule Ixway.Client.TransportTest do
  # Req defaults are application-wide, including callers of the default transports.
  use ExUnit.Case, async: false

  import Plug.Conn
  alias Ixway.Client
  alias Ixway.Client.{Annotations, Batches, Discovery, Economics}

  @moduletag obligation: "client.transport"
  @endpoint "https://ixway.example"
  @instance %{"product" => "ixway", "ingress_dialects" => %{"responses" => %{}}}
  @model %{
    "id" => "a",
    "ixway_default_for" => ["responses"],
    "ixway_ingress_dialects" => ["responses"]
  }

  setup do
    defaults = Req.default_options()
    on_exit(fn -> Req.default_options(defaults) end)
    Req.default_options(Keyword.put(defaults, :plug, {Req.Test, __MODULE__}))
  end

  @tag scenario: "discovery"
  test "only sends the model credential to the catalogue and requires an unambiguous default" do
    for {catalogue, expected} <- [
          {%{"data" => [@model]}, "a"},
          {%{"data" => [@model, %{@model | "id" => "b"}]}, nil},
          {%{
             "data" => [@model],
             "ixway_client" => %{"default_profile" => %{"status" => "unavailable"}}
           }, nil}
        ] do
      stub_models(catalogue)

      assert {:ok, %{default_model: ^expected}} =
               Client.doctor(@endpoint, "model-key", dialect: "responses")
    end
  end

  @tag scenario: "invalid"
  test "rejects malformed discovery documents and unsupported dialects" do
    assert {:error, :invalid_endpoint} = Discovery.check(nil, "key")
    Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{}))
    assert {:error, {:invalid_contract, :instance}} = Client.doctor(@endpoint, "model-key")
    Req.Test.stub(__MODULE__, &send_resp(&1, 200, "not json"))
    assert {:error, {:transport, {:invalid_json, 200}}} = Client.doctor(@endpoint, "model-key")

    for bad <- [%{}, %{"data" => [%{"id" => 1}]}] do
      stub_models(bad)
      assert {:error, {:invalid_contract, :models}} = Client.doctor(@endpoint, "model-key")
    end

    assert {:error, {:unsupported_dialect, "unknown"}} =
             Client.doctor(@endpoint, "model-key", dialect: :unknown)
  end

  @tag scenario: "unknown"
  test "ambiguous submissions surface an unknown outcome without retry" do
    Req.Test.stub(__MODULE__, fn conn ->
      send(self(), {:attempt, conn.request_path})
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, :transport_outcome_unknown} = Batches.submit(@endpoint, "key", %{})
    assert {:error, :transport_outcome_unknown} = Economics.evaluate(@endpoint, "key", %{})
    assert_received {:attempt, "/v1/ixway/batches"}
    assert_received {:attempt, "/v1/systemone"}
    refute_received {:attempt, _}
    assert {:error, {:transport, _}} = Client.doctor(@endpoint, "key")
    assert {:error, {:transport, _}} = post_annotation()
  end

  @tag scenario: "status"
  test "retains rejection status even without a structured error envelope" do
    Req.Test.stub(__MODULE__, fn conn -> conn |> put_status(429) |> Req.Test.json(%{}) end)
    assert {:error, {:http_status, 429}} = Client.doctor(@endpoint, "key")
    assert {:error, {:http, 429, nil, nil}} = Batches.cancel(@endpoint, "key", "id")
    assert {:ok, %{status: 429, error: nil}} = Economics.receipt(@endpoint, "key", "id")
    assert {:ok, %{status: 429}} = Economics.quote(@endpoint, "key", %{})
    assert {:error, {:http_status, 429}} = post_annotation()
  end

  @tag scenario: "credentials"
  test "uses separate model and annotation credentials and preserves pending advice" do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/api/telemetry/feedback" ->
          assert get_req_header(conn, "authorization") == ["Bearer telemetry"]
          assert get_req_header(conn, "x-ixway-key") == []
          send_resp(conn, 201, "")

        "/v1/ixway/compaction-advice" ->
          assert get_req_header(conn, "x-ixway-key") == ["key"]
          assert get_req_header(conn, "authorization") == []

          conn
          |> put_status(202)
          |> put_resp_header("x-ixway-request-id", "pending")
          |> Req.Test.json(%{})
      end
    end)

    assert :ok = post_annotation()
    assert {:ok, %{request_id: "pending", status: 202}} = Economics.advice(@endpoint, "key", %{})
    assert {:error, :invalid_endpoint} = Batches.result(nil, "key", "id", "item")
    assert {:error, :invalid_endpoint_or_key} = Economics.evaluate(@endpoint, "", %{})
  end

  defp stub_models(catalogue) do
    Req.Test.stub(__MODULE__, fn conn ->
      case conn.request_path do
        "/.well-known/ixway" ->
          assert get_req_header(conn, "x-ixway-key") == []
          Req.Test.json(conn, @instance)

        "/v1/models" ->
          assert get_req_header(conn, "x-ixway-key") == ["model-key"]
          Req.Test.json(conn, catalogue)
      end
    end)
  end

  defp post_annotation do
    Annotations.ReqTransport.post(@endpoint, "telemetry", "/api/telemetry/feedback", %{}, [])
  end
end
