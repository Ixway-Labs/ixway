defmodule IxwayWeb.DeveloperContractControllerTest do
  use IxwayWeb.ConnCase, async: false

  alias Ixway.ClientContract
  alias Ixway.Drain
  alias Ixway.Gateway.{Keys, ModelCatalog, Registry}
  alias IxwayWeb.APIContract

  @endpoint_owned MapSet.new([
                    {"post", "/v1/systemone"},
                    {"get", "/v1/models"},
                    {"post", "/v1/messages"},
                    {"post", "/v1/messages/count_tokens"},
                    {"post", "/v1/chat/completions"},
                    {"post", "/v1/completions"},
                    {"post", "/v1/embeddings"},
                    {"post", "/v1beta/models/{model}:generateContent"},
                    {"post", "/v1beta/models/{model}:streamGenerateContent"},
                    {"post", "/v1beta/models/{model}:countTokens"},
                    {"get", "/v1beta/models"},
                    {"get", "/v1beta/models/{model}"},
                    {"post", "/v1/responses"},
                    {"post", "/v1/traces"},
                    {"post", "/v1/logs"},
                    {"post", "/mcp"}
                  ])

  test "the generated contract describes interactive headers and native batch execution" do
    api = APIContract.openapi()
    parameters = get_in(api, ["paths", "/v1/messages", "post", "parameters"]) || []
    assert Enum.any?(parameters, &(&1["name"] == "x-ixway-priority"))

    schema =
      get_in(api, [
        "paths",
        "/v1/ixway/batches",
        "post",
        "requestBody",
        "content",
        "application/json",
        "schema"
      ])

    assert schema["properties"]["execution"]

    assert get_in(schema, ["properties", "queue", "properties", "max_wait_seconds", "maximum"]) ==
             300

    assert schema["properties"]["queue"]["additionalProperties"] == false
    assert get_in(schema, ["properties", "requests", "items", "properties", "headers"])

    assert get_in(api, [
             "paths",
             "/v1/ixway/requests/{id}",
             "get",
             "responses",
             "200",
             "content",
             "application/json",
             "schema",
             "$ref"
           ]) == "#/components/schemas/RequestReceiptResponse"

    equivalent = get_in(api, ["components", "schemas", "SubscriptionApiEquivalent"])
    assert equivalent["properties"]["billed"] == %{"const" => false}
    assert equivalent["properties"]["amount"]["type"] == ["string", "null"]
  end

  test "publishes version-matched discovery, OpenAPI, and conformance without authentication", %{
    conn: conn
  } do
    instance = conn |> get(~p"/.well-known/ixway") |> json_response(200)
    assert instance["product"] == "ixway"

    # The descriptor republishes the client contract's sections, so its shape
    # is versioned with that contract rather than separately; the conformance
    # major is the SDKs' compatibility number and stays apart.
    assert instance["schema_version"] == ClientContract.client()["schema_version"]
    assert instance["contract_version"] == ClientContract.version()
    assert instance["openapi_url"] == "/openapi.json"
    assert instance["models_url"] == "/v1/models"
    assert Map.has_key?(instance["ingress_dialects"], "responses")
    assert instance["embeddings"]["canonical_path"] == "/v1/embeddings"
    assert instance["embeddings"]["streaming"] == false
    assert instance["control_mcp"]["url"] == "/api/mcp"

    openapi = build_conn() |> get(~p"/openapi.json") |> json_response(200)
    assert openapi["openapi"] == "3.1.0"
    assert get_in(openapi, ["paths", "/v1/models", "get", "operationId"]) == "listModels"

    assert get_in(openapi, ["paths", "/api/admin/secrets", "post", "operationId"]) ==
             "putOperatorSecret"

    assert get_in(openapi, ["paths", "/api/admin/operations", "post", "responses", "202"])
    model_schema = get_in(openapi, ["components", "schemas", "Model"])
    assert "ixway_default_for" in model_schema["required"]
    assert "ixway_recommended" in model_schema["required"]
    assert model_schema["properties"]["ixway_provider"]["type"] == ["string", "null"]

    # Every chat entry is addressable from the Gemini wire too (ADR-0294), so
    # the published values must admit what `/v1/models` emits. Gemini names
    # its model in the path and has no catalogue default.
    assert model_schema["properties"]["ixway_ingress_dialects"]["items"]["enum"] ==
             ~w(anthropic openai_chat responses gemini)

    assert model_schema["properties"]["ixway_default_for"]["items"]["enum"] ==
             ~w(anthropic openai_chat responses)

    # The token limits are published by the projection, so a client generated
    # from this document has to be able to see them. Declared as plain
    # integers and deliberately absent from `required`: the catalogue omits a
    # limit it cannot look up rather than publishing null.
    assert model_schema["properties"]["max_input_tokens"]["type"] == "integer"
    assert model_schema["properties"]["max_tokens"]["type"] == "integer"
    assert model_schema["properties"]["ixway_release_date"]["format"] == "date"
    refute "ixway_release_date" in model_schema["required"]
    refute "max_input_tokens" in model_schema["required"]
    refute "max_tokens" in model_schema["required"]

    assert get_in(openapi, [
             "paths",
             "/api/admin/harness-bundles",
             "post",
             "operationId"
           ]) == "createHarnessBundle"

    manifest = build_conn() |> get(~p"/conformance/v1") |> json_response(200)
    assert manifest["contract_version"] == ClientContract.version()
    assert Enum.count(manifest["files"]) == 3

    client =
      build_conn()
      |> get(~p"/conformance/v1/client-contract.json")
      |> json_response(200)

    streaming =
      build_conn()
      |> get(~p"/conformance/v1/streaming-contract.json")
      |> json_response(200)

    economics =
      build_conn()
      |> get(~p"/conformance/v1/economics-contract.json")
      |> json_response(200)

    assert Enum.sort(economics["receipt"]["cost_states"]) == ~w(known partial unknown)
    assert client == ClientContract.client()
    assert streaming == ClientContract.streaming()

    assert List.last(client["model_catalogue"]["selection"]) ==
             "never_use_array_position_as_a_default"

    assert client["model_catalogue"]["wildcard_patterns_exposed"] == false
  end

  test "liveness is dependency-free and readiness reflects local routing state", %{conn: conn} do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    assert conn |> get(~p"/healthz") |> json_response(200) == %{
             "service" => "ixway",
             "status" => "ok"
           }

    fresh_credential_authority()
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(original, :backends, []))
    :ok = Registry.reload()

    unavailable = build_conn() |> get(~p"/readyz") |> json_response(503)
    assert unavailable == %{"reason" => "no_routable_backends", "status" => "not_ready"}

    put_routable_backend(original)
    assert ModelCatalog.entries() == []
    assert build_conn() |> get(~p"/readyz") |> json_response(200) == %{"status" => "ready"}
  end

  test "a draining node answers readiness 503 draining while liveness stays up", %{conn: conn} do
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Drain.reset()
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    fresh_credential_authority()
    put_routable_backend(original)
    assert build_conn() |> get(~p"/readyz") |> json_response(200) == %{"status" => "ready"}

    # One request in flight keeps the drain open for as long as the test needs.
    in_flight = :atomics.new(1, signed: true)
    :atomics.put(in_flight, 1, 1)
    test = self()

    drain =
      start_supervised!(
        Supervisor.child_spec(
          {Drain,
           name: nil,
           poll_ms: 5,
           timeout_ms: 30_000,
           in_flight: fn -> :atomics.get(in_flight, 1) end,
           on_drain: [fn -> send(test, :drain_started) end],
           flush: fn _budget -> :ok end},
          # Not restarted once the test stops it: a restart clears the flag.
          restart: :temporary
        )
      )

    stopping = Task.async(fn -> GenServer.stop(drain, :shutdown, :infinity) end)
    assert_receive :drain_started

    assert build_conn() |> get(~p"/readyz") |> json_response(503) == %{
             "status" => "draining",
             "reason" => "node_stopping"
           }

    assert build_conn() |> get("/readyz?surface=application") |> json_response(503) == %{
             "status" => "draining",
             "reason" => "node_stopping"
           }

    # Liveness failing during a drain would have the kubelet restart a node
    # that is finishing its requests on purpose.
    assert conn |> get(~p"/healthz") |> json_response(200) == %{
             "service" => "ixway",
             "status" => "ok"
           }

    :atomics.put(in_flight, 1, 0)
    assert Task.await(stopping) == :ok
  end

  test "managed restart needs fresh authority while setup remains independent of inference" do
    import Ixway.AuthorityFixtures
    {fixture, _user, binding} = Ixway.OIDCFixtures.external_user_fixture()
    original = Application.get_env(:ixway, Ixway.Gateway)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    fresh_credential_authority()
    put_routable_backend(original)

    assert build_conn() |> get("/readyz?surface=application") |> json_response(200) == %{
             "status" => "ready"
           }

    assert build_conn() |> get(~p"/readyz") |> json_response(200) == %{"status" => "ready"}

    :ok = Supervisor.terminate_child(Ixway.Supervisor, Ixway.ManagedAuthority)
    {:ok, _} = Supervisor.restart_child(Ixway.Supervisor, Ixway.ManagedAuthority)

    for path <- ["/readyz", "/readyz?surface=application"] do
      assert build_conn() |> get(path) |> json_response(503) == %{
               "status" => "not_ready",
               "reason" => "managed_authority_unavailable"
             }
    end

    assert build_conn() |> get(~p"/healthz") |> json_response(200) == %{
             "service" => "ixway",
             "status" => "ok"
           }

    publish_fixture(fixture, [binding], %{"revision" => 2, "inference_allowed" => false})

    assert build_conn() |> get("/readyz?surface=application") |> json_response(200) == %{
             "status" => "ready"
           }

    assert build_conn() |> get(~p"/readyz") |> json_response(503) == %{
             "status" => "not_ready",
             "reason" => "inference_not_allowed"
           }

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(original, :backends, []))
    :ok = Registry.reload()

    assert build_conn() |> get("/readyz?surface=application") |> json_response(200) == %{
             "status" => "ready"
           }

    publish_fixture(fixture, [binding], %{"revision" => 3})

    assert build_conn() |> get(~p"/readyz") |> json_response(503) == %{
             "status" => "not_ready",
             "reason" => "no_routable_backends"
           }
  end

  test "unknown readiness surfaces fail closed and the query is documented" do
    assert build_conn() |> get("/readyz?surface=unknown") |> json_response(503) == %{
             "status" => "not_ready",
             "reason" => "invalid_readiness_surface"
           }

    assert [%{"name" => "surface", "schema" => %{"enum" => ["inference", "application"]}}] =
             get_in(APIContract.openapi(), ["paths", "/readyz", "get", "parameters"])
  end

  test "every documented operation is owned by the endpoint plugs or Phoenix router" do
    router_operations =
      IxwayWeb.Router.__routes__()
      |> MapSet.new(fn route -> {to_string(route.verb), route.path} end)

    for operation <- APIContract.operations() do
      pair = {operation.method, router_path(operation.path)}

      assert MapSet.member?(@endpoint_owned, {operation.method, operation.path}) or
               MapSet.member?(router_operations, pair),
             "OpenAPI operation #{operation.method |> String.upcase()} #{operation.path} has no owner"
    end
  end

  # Readiness checks the credential authority before anything else, and its
  # snapshot is a 60s lease the sweep cannot renew from inside the SQL
  # sandbox. Without this the answer depends on whether an earlier module
  # happened to install one within the last minute — on a slow suite, not.
  defp fresh_credential_authority, do: :ok = Keys.warm_cache()

  defp put_routable_backend(original) do
    Application.put_env(
      :ixway,
      Ixway.Gateway,
      Keyword.put(original, :backends, [
        %{
          id: "readiness-test",
          dialect: :anthropic,
          base_url: "http://127.0.0.1:11434",
          auth: :none,
          # Routable but publishing nothing: readiness is about having a
          # backend at all, not about the catalogue.
          models: [],
          priority: 10
        }
      ])
    )

    :ok = Registry.reload()
  end

  defp router_path(openapi_path) do
    Regex.replace(~r/{([^}]+)}/, openapi_path, ":\\1")
  end
end
