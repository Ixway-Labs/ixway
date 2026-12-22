defmodule IxwayWeb.APIContractDetailsTest do
  use ExUnit.Case, async: true

  alias Ixway.ClientContract
  alias Ixway.Observe.RoutingFeedback
  alias Ixway.Query.Spec
  alias IxwayWeb.APIContract

  test "inference entries include identity and trace correlation headers without duplicates" do
    assertions = Map.values(ClientContract.client()["model_assertions"])

    for path <-
          ~w(/v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/completions /v1/embeddings /v1/responses) do
      parameters = operation(path, "post")["parameters"]
      names = Enum.map(parameters, & &1["name"])

      for name <-
            assertions ++
              ~w(x-ixway-agent-id x-ixway-parent-agent-id x-ixway-user x-ixway-task-id traceparent tracestate) do
        assert name in names, "#{path} omits #{name}"
      end

      assert Enum.uniq(names) == names
    end
  end

  test "health and metrics describe their actual status and access policies" do
    refute Map.has_key?(operation("/healthz")["responses"], "503")
    assert operation("/readyz")["responses"]["503"]["description"] =~ "draining"

    metrics = operation("/metrics")
    assert %{} in metrics["security"]
    assert %{"MetricsBearer" => []} in metrics["security"]
    assert metrics["description"] =~ "socket peer"
    assert metrics["responses"]["200"]["content"]["application/openmetrics-text"]
  end

  test "receipt reconciliation documents authentication failures and its retry delay" do
    responses = operation("/v1/ixway/requests/{id}")["responses"]

    assert responses["default"]["content"]["application/json"]["schema"]["$ref"] ==
             "#/components/schemas/Error"

    assert responses["202"]["headers"]["retry-after"]
  end

  test "count_tokens publishes gateway disclosure headers on its JSON response" do
    response = operation("/v1/messages/count_tokens", "post")["responses"]["200"]
    assert response["headers"]["x-ixway-request-id"]
    assert response["headers"]["x-ixway-resolved-model"]
    refute Map.has_key?(response["content"], "text/event-stream")
  end

  test "routing feedback describes the fields validated by the receiver" do
    schema = request_schema("/v1/ixway/feedback")
    assert schema["required"] == ~w(decision_id outcome)
    assert schema["properties"]["decision_id"]["format"] == "uuid"
    assert schema["properties"]["outcome"]["enum"] == RoutingFeedback.outcomes()
    assert schema["properties"]["source"]["enum"] == RoutingFeedback.sources()
    assert schema["properties"]["source"]["default"] == "human"
  end

  test "allocation recovery documents its required attestation and revision" do
    base = "/api/admin/routing/allocations/{backend}"
    assert request_schema(base <> "/fence")["required"] == ["owner"]
    release = request_schema(base <> "/release")
    assert release["required"] == ~w(owner revision upstream_stopped evidence)
    assert release["properties"]["upstream_stopped"]["const"] == true
    assert release["properties"]["evidence"]["description"] =~ "10 to 2048 bytes"
    assert release["properties"]["evidence"]["maxLength"] == 2048
  end

  test "organization list filters are query parameters on reads only" do
    for path <- ~w(/api/admin/org/tree /api/admin/org/principals /api/admin/org/units) do
      assert Enum.any?(
               operation(path)["parameters"],
               &(&1["name"] == "project_id" and &1["in"] == "query")
             )
    end

    assert [%{"name" => "principal_id", "in" => "query"}] =
             Enum.map(
               operation("/api/admin/org/identities")["parameters"],
               &Map.take(&1, ["name", "in"])
             )

    refute Map.has_key?(operation("/api/admin/org/principals", "post"), "parameters")
  end

  test "quotes state the receiver's routing header and payload bounds" do
    schema = request_schema("/v1/ixway/quotes")
    assert schema["properties"]["headers"]["maxProperties"] == 24
    assert schema["properties"]["headers"]["additionalProperties"]["description"] =~ "1024 bytes"
    assert schema["description"] =~ "512 KiB"
  end

  test "the query entry supplies a usable spec example and schema discovery" do
    schema = request_schema("/api/admin/query")
    assert schema["required"] == ["from"]
    assert schema["description"] =~ "/api/admin/query/describe"
    assert {:ok, _spec} = Spec.parse(hd(schema["examples"]))
  end

  test "telemetry schemas expose span correlation, feedback values and artifact metadata" do
    schemas = APIContract.openapi()["components"]["schemas"]
    feedback = schemas["FeedbackInput"]["properties"]
    assert feedback["span_id"]["pattern"] == "^[0-9a-fA-F]{16}$"
    assert feedback["score"]["type"] == ["number", "string", "null"]
    assert feedback["comment"]["type"] == ["string", "null"]
    artifact = schemas["ArtifactInput"]["properties"]
    assert artifact["content_sha256"]["pattern"] == "^[0-9a-fA-F]{64}$"
    assert artifact["metadata"]["description"] =~ "16384 bytes"

    assert schemas["OutcomeInput"]["properties"]["value"]["type"] ==
             ~w(boolean number string object array)
  end

  defp operation(path, method \\ "get"), do: APIContract.openapi()["paths"][path][method]

  defp request_schema(path) do
    operation(path, "post")["requestBody"]["content"]["application/json"]["schema"]
  end
end
