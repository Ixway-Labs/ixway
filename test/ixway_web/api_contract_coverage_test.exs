defmodule IxwayWeb.APIContractCoverageTest do
  @moduledoc """
  The OpenAPI document owns ixway's routes, so every route under the two
  API prefixes the router answers — `/api/` and `/v1/ixway/` — has an
  operation in `IxwayWeb.APIContract`, and every operation under them is
  routed. The same comparison covers public discovery, health and metrics
  controllers outside those prefixes.

  Twenty-five routed endpoints (the org model, the query surface, billing,
  allocation fences, routing feedback) once shipped with no operation, so
  `/openapi.json` and `/api-docs` silently described a smaller API than the
  one running. The router is the authority on what exists; this compares
  the two in both directions so neither can drift again.

  Paths the model-traffic plug serves (`/v1/messages` and the rest) never
  reach the router and are documented from `Ixway.ClientContract`, so they
  are outside this comparison.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.APIContract

  @prefixes ["/api/", "/v1/ixway/", "/internal/management/"]
  @plug_paths ~w(/v1/models /v1beta/models /v1beta/models/{model} /v1beta/models/{model}:generateContent /v1beta/models/{model}:streamGenerateContent /v1beta/models/{model}:countTokens /v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/completions /v1/embeddings /v1/responses /v1/systemone /v1/traces /v1/logs /mcp)

  # Deliberately not operations: the reserved-prefix catch-all that answers
  # every unserved `/v1/ixway` path with a JSON 404 rather than HTML, and the
  # control MCP's non-POST catch-all, which answers its JSON 405.
  @exempt MapSet.new([{"*", "/v1/ixway"}, {"*", "/v1/ixway/{path}"}, {"*", "/api/mcp"}])

  defp routed do
    for route <- Phoenix.Router.routes(IxwayWeb.Router),
        public_api_route?(route),
        key = {route.verb |> to_string() |> String.downcase(), openapi_path(route.path)},
        not MapSet.member?(@exempt, key),
        into: MapSet.new(),
        do: key
  end

  defp documented do
    for operation <- APIContract.operations(),
        operation.path not in @plug_paths,
        into: MapSet.new(),
        do: {operation.method, operation.path}
  end

  # `/org/units/:unit_id` → `/org/units/{unit_id}`; a glob is a parameter too.
  defp openapi_path(path), do: Regex.replace(~r/[:*]([A-Za-z_]+)/, path, "{\\1}")

  defp public_api_route?(route),
    do:
      String.starts_with?(route.path <> "/", @prefixes) or
        route.plug in [IxwayWeb.DeveloperContractController, IxwayWeb.MetricsController]

  test "every routed API endpoint has an operation in the contract" do
    missing = routed() |> MapSet.difference(documented()) |> Enum.sort()

    assert missing == [],
           "routed but absent from IxwayWeb.APIContract (add an operation):\n  " <>
             Enum.map_join(missing, "\n  ", fn {method, path} ->
               "#{String.upcase(method)} #{path}"
             end)
  end

  test "every documented API operation is routed" do
    stale = documented() |> MapSet.difference(routed()) |> Enum.sort()

    assert stale == [],
           "documented but not routed (remove or fix the operation):\n  " <>
             Enum.map_join(stale, "\n  ", fn {method, path} ->
               "#{String.upcase(method)} #{path}"
             end)
  end

  test "operation ids are unique, so each can be linked to" do
    ids = Enum.map(APIContract.operations(), & &1.id)
    assert ids -- Enum.uniq(ids) == []
  end

  test "all inference endpoints document the optional client-reported harness header" do
    paths = APIContract.openapi()["paths"]

    for path <-
          ~w(/v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/completions /v1/responses /v1beta/models/{model}:generateContent /v1beta/models/{model}:streamGenerateContent) do
      header = Enum.find(paths[path]["post"]["parameters"], &(&1["name"] == "x-ixway-harness"))
      assert header["required"] == false

      assert header["schema"]["enum"] ==
               ~w(codex claude-code cursor opencode pi lemieux aider cline roo-code kilo-code
                  continue zed goose copilot-vscode copilot-cli crush droid qwen-code junie
                  oh-my-pi gemini-cli)
    end
  end

  test "all inference endpoints publish the bounded descriptive work-context header" do
    paths = APIContract.openapi()["paths"]

    for path <-
          ~w(/v1/messages /v1/messages/count_tokens /v1/chat/completions /v1/completions /v1/responses /v1beta/models/{model}:generateContent /v1beta/models/{model}:streamGenerateContent) do
      header =
        Enum.find(paths[path]["post"]["parameters"], &(&1["name"] == "x-ixway-work-context"))

      assert header["required"] == false
      assert header["schema"]["maxLength"] == 1024
      object = header["schema"]["contentSchema"]
      assert object["additionalProperties"] == false
      assert object["minProperties"] == 1
      assert Map.keys(object["properties"]) |> Enum.sort() == ~w(name repository workspace)
      assert header["description"] =~ "never authorization"
    end

    contract = Ixway.ClientContract.client()["work_context"]
    assert contract["header"] == "x-ixway-work-context"
    assert contract["max_utf8_bytes"] == 1024
    assert contract["authorization"] == false
    assert contract["requires_raw_capture"] == false
  end

  test "Codex lifecycle documents reconnect inputs without requiring bodies on pause or revoke" do
    operation = APIContract.openapi()["paths"]["/api/admin/codex-accounts/{id}/{action}"]["post"]
    body = operation["requestBody"]
    assert body["required"] == false
    assert body["description"] =~ "action=reconnect"
    assert body["description"] =~ "expected_revision"
    assert body["description"] =~ "ownership_confirmed=true"

    assert body["content"]["application/json"]["schema"] == %{
             "$ref" => "#/components/schemas/OpenObject"
           }
  end

  test "tenant diagnostics advertise a distinct trusted composition assertion" do
    capability = APIContract.instance()["management"]["optional"]["tenant_runtime_metrics"]
    assert capability["schema_version"] == 1
    assert capability["authentication"] == "shared_runtime_assertion"

    operation = APIContract.openapi()["paths"][capability["url"]]["get"]
    assert operation["security"] == [%{"TenantRuntimeAssertion" => []}]

    assert operation["responses"]["200"]["content"]["application/json"]["schema"] == %{
             "$ref" => "/conformance/v1/management-contract.json#/$defs/tenant_runtime_metrics"
           }
  end

  test "mutation contracts expose current revisions without requiring them on creation" do
    document = APIContract.openapi()
    schemas = document["components"]["schemas"]

    assert request_ref(document, "/api/admin/keys", "post") == "VirtualKeyInput"
    assert request_ref(document, "/api/admin/keys/{name}", "patch") == "VirtualKeyUpdateInput"
    assert schemas["VirtualKeyInput"]["required"] == ["name"]
    assert request_ref(document, "/api/admin/projects", "post") == "ProjectInput"

    assert request_ref(document, "/api/admin/projects/{project_id}", "patch") ==
             "ProjectUpdateInput"

    assert schemas["ProjectInput"]["required"] == ~w(slug name)

    for name <- ~w(VirtualKeyUpdateInput ProjectUpdateInput) do
      assert schemas[name]["anyOf"] ==
               [%{"required" => ["revision"]}, %{"required" => ["expected_version"]}]

      assert schemas[name]["properties"]["revision"]["minimum"] == 1
      assert schemas[name]["properties"]["expected_version"]["minimum"] == 1
    end

    assert request_ref(document, "/api/admin/settings/{key}", "put") == "SettingInput"
    assert request_ref(document, "/api/admin/settings/{key}", "delete") == "SettingResetInput"
    assert schemas["SettingInput"]["required"] == ~w(value revision)
    assert schemas["SettingResetInput"]["required"] == ["revision"]
    assert schemas["SettingResetInput"]["properties"]["revision"]["minimum"] == 0
  end

  test "credential contracts declare delegated custody and immutable authority" do
    schemas = APIContract.openapi()["components"]["schemas"]

    for name <- ~w(VirtualKeyInput TelemetryCredentialInput HarnessBundleInput) do
      assert schemas[name]["properties"]["custody_kind"]["enum"] == ~w(personal service system)
      assert schemas[name]["properties"]["service_custodian_user_id"]["format"] == "uuid"
      refute Map.has_key?(schemas[name]["properties"], "issued_by_user_id")
    end

    for name <- ~w(TelemetryCredentialInput HarnessBundleInput) do
      refute Map.has_key?(schemas[name]["properties"], "owner_user_id")
      refute Map.has_key?(schemas[name]["properties"], "application_id")
    end

    assert schemas["VirtualKeyInput"]["properties"]["owner_user_id"]["format"] == "uuid"

    assert schemas["VirtualKeyInput"]["properties"]["owner_user_id"]["description"] =~
             "project administration"

    assert schemas["VirtualKeyInput"]["properties"]["application_id"]["format"] == "uuid"

    assert schemas["VirtualKeyInput"]["properties"]["application_id"]["description"] =~
             "must belong to this project"

    update_fields = schemas["VirtualKeyUpdateInput"]["properties"]
    refute Map.has_key?(update_fields, "project_id")
    refute Map.has_key?(update_fields, "custody_kind")
    refute Map.has_key?(update_fields, "owner_user_id")
    refute Map.has_key?(update_fields, "application_id")
    assert update_fields["service_custodian_user_id"]["format"] == "uuid"
    assert schemas["VirtualKeyInput"]["properties"]["expires_at"]["format"] == "date-time"
    assert schemas["VirtualKeyInput"]["properties"]["expires_at"]["type"] == ["string", "null"]

    assert schemas["VirtualKeyUpdateInput"]["properties"]["expires_at"]["type"] == [
             "string",
             "null"
           ]

    assert schemas["TelemetryCredentialInput"]["properties"]["expires_at"]["type"] == "string"
    assert schemas["ProjectInput"]["properties"]["credential_max_days"]["maximum"] == 365

    assert schemas["ProjectInput"]["properties"]["credential_budget_window"]["enum"] ==
             ["daily", "weekly", "monthly", nil]

    assert schemas["VirtualKeyInput"]["properties"]["allowed_intents"]["description"] =~
             "does not restrict every concrete provider/model route"
  end

  defp request_ref(document, path, method) do
    reference =
      get_in(document, [
        "paths",
        path,
        method,
        "requestBody",
        "content",
        "application/json",
        "schema",
        "$ref"
      ])

    String.replace_prefix(reference, "#/components/schemas/", "")
  end
end
