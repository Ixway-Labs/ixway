# Portions of this file are copied from NVIDIA-NeMo/Switchyard (commit cf958179),
# whose source files carry this notice:
#   SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
#   SPDX-License-Identifier: Apache-2.0
defmodule Ixway.Gateway.Routing.External.CodecTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.External.Codec

  # Captured verbatim from NVIDIA-NeMo/Switchyard
  # `crates/switchyard-server/tests/server.rs`,
  # `decision_returns_callable_target_and_routing_answer` (Apache-2.0, commit
  # cf958179dd1d2f7237beca938db3010d02f2427a) — the request sent to, and the
  # response asserted from, `POST /v1/decision` for an `llm_classifier`
  # route with no escalation. The mock upstream's dynamic `base_url` is
  # pinned to a literal here; every other byte is what the upstream test
  # sends and asserts, including the full-body `assert_eq!` on the response.
  @decision_only_request """
  {
    "input_format": "openai_chat",
    "request": {
      "model": "switchyard/classify",
      "messages": [{"role": "user", "content": "bounded task"}]
    }
  }
  """

  @decision_only_response """
  {
    "selected": {
      "target": "economy",
      "model": "model/weak",
      "llm_client": {"format": "openai_chat", "base_url": "http://127.0.0.1:4010"},
      "extra_body": {"service_tier": "priority"}
    },
    "fallbacks": [{
      "target": "quality",
      "model": "model/strong",
      "llm_client": {"format": "openai_chat", "base_url": "http://127.0.0.1:4010"},
      "extra_body": {}
    }]
  }
  """

  # The same test's second call, against the `switchyard/escalation` route,
  # which *does* call an answer model. `server.rs` asserts only the
  # fields quoted in the comment below (via indexing, not a full-body
  # `assert_eq!`), so the surrounding shape is filled in from
  # `DecisionResponse`/`DecisionTargetResponse`'s own field list rather than
  # invented — every field present here is one the struct declares.
  @response_producing_response """
  {
    "selected": {
      "target": "economy",
      "model": "model/weak",
      "llm_client": {"format": "openai_chat", "base_url": "http://127.0.0.1:4010"},
      "extra_body": {}
    },
    "fallbacks": [],
    "response": {
      "model": "model/weak",
      "choices": [{"message": {"role": "assistant", "content": "ok"}}]
    }
  }
  """

  describe "encode/2" do
    test "wraps an already-prepared request under the verified envelope" do
      request = Jason.decode!(@decision_only_request)["request"]

      assert Codec.encode(:openai_chat, request) == %{
               "input_format" => "openai_chat",
               "request" => request
             }
    end

    test "stamps each of Switchyard's three input formats" do
      assert Codec.encode(:anthropic_messages, %{})["input_format"] == "anthropic_messages"
      assert Codec.encode(:openai_chat, %{})["input_format"] == "openai_chat"
      assert Codec.encode(:openai_responses, %{})["input_format"] == "openai_responses"
    end

    test "never touches the request map's own content" do
      request = %{"model" => "route-id", "messages" => [%{"role" => "user", "content" => "hi"}]}
      assert Codec.encode(:anthropic_messages, request)["request"] == request
    end
  end

  describe "decode/1" do
    test "decodes a decision-only response — no 'response' key, per Rust's skip_serializing_if" do
      body = Jason.decode!(@decision_only_response)

      assert {:ok, decision} = Codec.decode(body)

      assert decision.selected == %{
               target: "economy",
               model: "model/weak",
               format: "openai_chat",
               base_url: "http://127.0.0.1:4010",
               extra_body: %{"service_tier" => "priority"}
             }

      assert decision.fallbacks == [
               %{
                 target: "quality",
                 model: "model/strong",
                 format: "openai_chat",
                 base_url: "http://127.0.0.1:4010",
                 extra_body: %{}
               }
             ]

      assert decision.response == nil
    end

    test "decodes a response-producing decision, on the fields server.rs itself asserts" do
      body = Jason.decode!(@response_producing_response)

      assert {:ok, decision} = Codec.decode(body)
      assert decision.selected.target == "economy"
      assert decision.fallbacks == []
      assert decision.response["model"] == "model/weak"

      assert get_in(decision.response, ["choices", Access.at(0), "message", "content"]) ==
               "ok"
    end

    test "an explicit null response decodes the same as an omitted one" do
      body = Jason.decode!(@decision_only_response) |> Map.put("response", nil)
      assert {:ok, %{response: nil}} = Codec.decode(body)
    end

    test "a missing selected key fails closed rather than raising" do
      assert {:error, _reason} = Codec.decode(%{"fallbacks" => []})
    end

    test "a fallback missing its llm_client fails closed" do
      body =
        Jason.decode!(@decision_only_response)
        |> put_in(["fallbacks"], [
          %{"target" => "quality", "model" => "model/strong", "extra_body" => %{}}
        ])

      assert {:error, _reason} = Codec.decode(body)
    end

    test "a target with the wrong field types fails closed" do
      body = %{
        "selected" => %{
          "target" => 1,
          "model" => "m",
          "llm_client" => %{"format" => "openai_chat", "base_url" => "http://x"},
          "extra_body" => %{}
        },
        "fallbacks" => []
      }

      assert {:error, _reason} = Codec.decode(body)
    end

    test "a non-map, non-decision body fails closed instead of raising" do
      assert {:error, _reason} = Codec.decode("not a decision")
      assert {:error, _reason} = Codec.decode([1, 2, 3])
      assert {:error, _reason} = Codec.decode(nil)
      assert {:error, _reason} = Codec.decode(%{})
    end
  end
end
