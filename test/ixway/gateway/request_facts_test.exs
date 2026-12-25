defmodule Ixway.Gateway.RequestFactsTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.{Capability, RequestFacts}

  test "the frozen Chat image has the same demand as Anthropic" do
    fixtures = File.read!("test/fixtures/local_inference/request_pairs.json") |> Jason.decode!()
    assert Capability.required(fixtures["chat_image"]) == [:vision]
    assert Capability.required(fixtures["anthropic_image_a"]) == [:vision]
  end

  test "replayed tools and multimodal Responses demand survive projection" do
    facts =
      RequestFacts.project(
        %{
          "input" => [
            %{"type" => "function_call_output", "output" => "ok"},
            %{
              "role" => "user",
              "content" => [
                %{"type" => "input_image", "image_url" => "https://example.invalid/a"},
                %{"type" => "input_audio", "data" => "AA=="}
              ]
            }
          ],
          "previous_response_id" => "resp-owned",
          "reasoning" => %{"effort" => "high"},
          "text" => %{"format" => %{"type" => "json_schema", "name" => "answer"}},
          "max_output_tokens" => 128
        },
        dialect: :openai_responses,
        input_bytes: 500
      )

    assert facts.version == 1
    assert facts.status == :complete
    assert facts.required_capabilities == [:tools, :vision, :audio]
    assert facts.state_references == %{"previous_response_id" => "resp-owned"}
    assert facts.reasoning == %{"reasoning" => %{"effort" => "high"}}
    assert facts.structured_output == %{"type" => "json_schema", "name" => "answer"}
    assert facts.max_output_tokens == 128
    assert facts.input_bytes == 500
  end

  test "stored state covers every way a Responses body continues provider context" do
    turn = %{"role" => "user", "content" => "next"}

    for body <- [
          %{"input" => [turn], "previous_response_id" => "resp_1"},
          %{"input" => [turn], "conversation" => "conv_1"},
          %{"input" => [turn], "conversation" => %{"id" => "conv_1"}},
          %{"input" => [%{"type" => "item_reference", "id" => "msg_1"}, turn]},
          %{"input" => [%{"id" => "msg_1"}, turn]},
          %{"input" => [%{"type" => nil, "id" => "msg_1"}, turn]}
        ] do
      assert RequestFacts.project(body).stored_state, inspect(body)
      assert RequestFacts.stored_state?(body)
      assert RequestFacts.project(body).state_references != %{}
    end

    for body <- [
          %{"input" => [turn]},
          %{"input" => "a bare string"},
          %{"input" => [turn], "previous_response_id" => nil, "conversation" => nil},
          %{"input" => [turn], "store" => true},
          %{"input" => [Map.put(turn, "id", "msg_1")]},
          %{"input" => [Map.merge(turn, %{"id" => "msg_1", "type" => nil})]},
          %{"input" => [Map.merge(turn, %{"id" => "msg_1", "type" => "message"})]},
          %{"input" => [%{"type" => "reasoning", "id" => "rs_1", "summary" => []}]},
          %{"input" => [%{"type" => "function_call", "id" => "fc_1", "call_id" => "call_1"}]},
          %{"input" => [%{"id" => nil}, %{"id" => 1}, %{}, "text", nil, turn]}
        ] do
      refute RequestFacts.project(body).stored_state, inspect(body)
      refute RequestFacts.stored_state?(body)
    end

    refute RequestFacts.project(:not_a_map).stored_state

    for item <- [%{"type" => "item_reference", "id" => "msg_1"}, %{"id" => "msg_1"}] do
      assert RequestFacts.project(%{"input" => [item]}).state_references ==
               %{"item_reference" => true}
    end
  end

  test "an item_reference past the scan limit still counts as stored state" do
    filler = for _ <- 1..5_000, do: %{"role" => "user", "content" => "x"}
    body = %{"input" => filler ++ [%{"type" => "item_reference", "id" => "msg_late"}]}
    facts = RequestFacts.project(body)

    assert facts.status == :truncated
    assert facts.stored_state
  end

  test "bounded traversal never represents truncated demand as absence" do
    facts =
      RequestFacts.project(%{"messages" => List.duplicate(%{"content" => "x"}, 100)},
        max_nodes: 4
      )

    assert facts.status == :truncated
    assert facts.unknown == [:scan_limit]
    assert facts.required_capabilities == []
    assert RequestFacts.project(%{}).status == :complete
    assert RequestFacts.project(nil).status == :unknown
  end

  test "Chat history and nested Anthropic tool results retain requirements" do
    assert [:tools] ==
             Capability.required(%{"messages" => [%{"role" => "tool", "content" => "ok"}]})

    assert [:tools, :vision] ==
             Capability.required(%{
               "messages" => [
                 %{
                   "content" => [
                     %{
                       "type" => "tool_result",
                       "content" => [%{"type" => "image", "source" => %{}}]
                     }
                   ]
                 }
               ]
             })

    assert [] ==
             Capability.required(%{
               "tools" => [],
               "response_format" => %{"type" => "json_object"}
             })
  end

  test "overlapping output controls cannot understate the strict work bound" do
    facts = RequestFacts.project(%{"max_output_tokens" => 32, "max_tokens" => 4_096})
    assert facts.max_output_tokens == 4_096
    facts = RequestFacts.project(%{"max_tokens" => 32, "options" => %{"num_predict" => -1}})
    assert facts.max_output_tokens == nil
  end

  test "unbounded controls are unknown and do not retain their payload" do
    facts = RequestFacts.project(%{"previous_response_id" => String.duplicate("x", 10_000)})
    assert facts.status == :unknown
    assert facts.state_references == :unknown
    assert facts.unknown == [:control_limit]
    assert :erlang.external_size(facts) < 1_024
    assert RequestFacts.project(%{"text" => "invalid", "options" => false}).status == :complete
  end
end
