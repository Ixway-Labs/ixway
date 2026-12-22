defmodule IxwayWeb.APIContractErrorsTest do
  @moduledoc """
  The OpenAPI document describes exactly two error shapes (ADR-0136): `Error`,
  ixway's envelope, referenced by every ixway-owned operation, and
  `ProviderError`, referenced only by the provider-dialect routes. Before, one
  open `Error` object claimed to be "dialect-shaped" for every operation, so
  the document could not tell an SDK author what an admin refusal looked like.
  """

  use ExUnit.Case, async: true

  alias IxwayWeb.{APIContract, ErrorEnvelope, MachineApi}

  @error "#/components/schemas/Error"
  @provider_error "#/components/schemas/ProviderError"

  # The health checks answer 503 with the same document they answer 200 with —
  # `{"status": "not_ready", "reason": …}` — for an orchestrator that reads
  # only the status. That is a state, not a refusal.
  @health ["/healthz", "/readyz"]

  defp error_refs do
    for {path, methods} <- APIContract.openapi()["paths"],
        path not in @health,
        {method, operation} <- methods,
        {status, response} <- operation["responses"],
        not String.starts_with?(status, "2"),
        ref = get_in(response, ["content", "application/json", "schema", "$ref"]),
        do: {method, path, status, ref}
  end

  test "Error is the envelope: an error object with a type and a message" do
    schema = APIContract.openapi()["components"]["schemas"]["Error"]

    assert schema["required"] == ["error"]
    assert schema["additionalProperties"] == false

    error = schema["properties"]["error"]
    assert error["required"] == ["type", "message"]
    assert Map.keys(error["properties"]) |> Enum.sort() == ["details", "message", "type"]
    assert error["properties"]["type"]["pattern"] == "^[a-z][a-z0-9_]*$"
  end

  test "what the helper sends is what the schema describes" do
    schema = APIContract.openapi()["components"]["schemas"]["Error"]
    properties = schema["properties"]["error"]["properties"]

    body = ErrorEnvelope.body(:invalid_request, "Fix it.", %{"fields" => %{"name" => ["x"]}})

    assert Map.keys(body) == schema["required"]
    assert Map.keys(body["error"]) -- Map.keys(properties) == []
    assert body["error"]["type"] =~ Regex.compile!(properties["type"]["pattern"])
  end

  test "every ixway-owned operation's errors reference Error, every dialect route ProviderError" do
    refs = error_refs()
    assert refs != []

    for {method, path, status, ref} <- refs do
      expected = if MachineApi.dialect?(path), do: @provider_error, else: @error

      assert ref == expected,
             "#{String.upcase(method)} #{path} #{status} references #{ref}, expected #{expected}"
    end
  end

  test "the dialect routes and the ixway routes are both present, so the split is real" do
    paths = MapSet.new(error_refs(), fn {_method, path, _status, ref} -> {path, ref} end)

    assert {"/v1/messages", @provider_error} in paths
    assert {"/v1/chat/completions", @provider_error} in paths
    assert {"/v1/models", @provider_error} in paths
    assert {"/api/admin/keys", @error} in paths
    assert {"/v1/ixway/quotes", @error} in paths
    assert {"/v1/systemone", @error} in paths
    assert {"/v1/traces", @error} in paths
  end

  test "Error publishes the one status each type is answered under, as served" do
    served = APIContract.openapi() |> Jason.encode!() |> Jason.decode!()
    table = served["components"]["schemas"]["Error"]["x-ixway-status-by-type"]

    # One object keyed by type cannot state a type twice; what it must do is
    # match the table the replies are actually sent from.
    assert table == ErrorEnvelope.statuses()
    assert table["not_found"] == 404
    assert table["disabled"] == 503
    assert served["components"]["schemas"]["Error"]["description"] =~ "follows error.type"
  end

  test "every error status an ixway operation declares is one a type is answered under" do
    statuses = ErrorEnvelope.statuses() |> Map.values() |> MapSet.new()

    declared =
      for {method, path, status, @error} <- error_refs(),
          status != "default",
          do: {method, path, String.to_integer(status)}

    assert declared != []

    for {method, path, status} <- declared do
      assert status in statuses,
             "#{String.upcase(method)} #{path} declares #{status}, which no error type answers with"
    end
  end

  test "an operation summary that names a status names one the table answers with" do
    statuses = ErrorEnvelope.statuses() |> Map.values() |> MapSet.new()

    for {path, methods} <- APIContract.openapi()["paths"],
        not MachineApi.dialect?(path),
        {_method, operation} <- methods,
        [status] <- Regex.scan(~r/\b([45]\d\d)\b/, operation["summary"], capture: :all_but_first) do
      assert String.to_integer(status) in statuses, "#{path}: #{operation["summary"]}"
    end
  end

  test "/metrics refuses in plain text and claims neither JSON shape" do
    default = APIContract.openapi()["paths"]["/metrics"]["get"]["responses"]["default"]
    assert Map.keys(default["content"]) == ["text/plain"]
  end
end
