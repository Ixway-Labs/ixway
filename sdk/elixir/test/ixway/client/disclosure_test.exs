defmodule Ixway.Client.DisclosureTest do
  use ExUnit.Case, async: true

  alias Ixway.Client.Disclosure

  test "parses case-insensitive disclosure headers" do
    headers = [
      {"X-Ixway-Session-Id", "session-1"},
      {"x-ixway-resolved-model", "openai/gpt-5-mini"},
      {"x-ixway-resolved-backend", "openai"},
      {"x-ixway-policy", "default"},
      {"x-ixway-resolution-reason", "declared_order"},
      {"x-ixway-decision-id", "decision-1"},
      {"x-ixway-request-id", "request-1"}
    ]

    assert {:ok, disclosure} = Disclosure.parse(headers)
    assert disclosure.session_id == "session-1"
    assert disclosure.model == "openai/gpt-5-mini"
    assert disclosure.backend == "openai"
    assert disclosure.policy == "default"
    assert disclosure.reason == "declared_order"
    assert disclosure.decision_id == "decision-1"
    assert disclosure.request_id == "request-1"
  end

  test "recognizes Req's map-of-lists response header shape" do
    response = %Req.Response{
      status: 200,
      headers: %{
        "x-ixway-session-id" => ["session-1"],
        "x-ixway-resolved-model" => ["local/llama"],
        "x-ixway-resolved-backend" => ["ollama"],
        "x-ixway-policy" => ["local-first"],
        "x-ixway-resolution-reason" => ["pinned"],
        "x-ixway-decision-id" => ["decision-1"]
      }
    }

    assert {:ok, %Disclosure{reason: "pinned"}} = Disclosure.parse(response)
  end

  test "rejects a normal non-intent response" do
    assert {:error, :not_intent_response} =
             Disclosure.parse(%{"content-type" => "application/json"})
  end

  test "malformed header containers and values cannot invent a disclosure" do
    for headers <- [nil, [:malformed], %{"x-ixway-session-id" => [false]}] do
      assert {:error, :not_intent_response} = Disclosure.parse(%{headers: headers})
    end
  end
end
