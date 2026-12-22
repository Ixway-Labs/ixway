defmodule Ixway.SemanticCache.RequestTest do
  use ExUnit.Case, async: true
  alias Ixway.SemanticCache.Request

  @scope %{
    version: "v1",
    tenant: "key-a",
    backend: "local",
    model: "m",
    dialect: :anthropic,
    treatment: "gateway-v1"
  }

  test "complete semantics and deployment scope distinguish exact identities" do
    pairs = File.read!("test/fixtures/local_inference/request_pairs.json") |> Jason.decode!()
    body = pairs["anthropic_image_a"]
    base = Request.identity(body, @scope, %{revision: "one"})
    refute base == Request.identity(pairs["anthropic_image_b"], @scope, %{revision: "one"})
    assert Request.embedding_text(body) == "Describe this image"
    assert Request.embedding_text(body) == Request.embedding_text(pairs["anthropic_image_b"])

    for changed <- [
          Map.put(body, "system", "new system"),
          Map.put(body, "tools", [%{"name" => "different"}]),
          Map.put(body, "response_format", %{"type" => "json_schema"}),
          Map.put(body, "messages", [%{"role" => "tool", "content" => "new result"}])
        ] do
      refute base == Request.identity(changed, @scope, %{revision: "one"})
    end

    for changed <- [
          %{@scope | tenant: "key-b"},
          %{@scope | backend: "other"},
          %{@scope | treatment: "gateway-v2"}
        ] do
      refute base == Request.identity(body, changed, %{revision: "one"})
    end

    refute base == Request.identity(body, @scope, %{revision: "two"})
  end

  test "mutable external references and stateful tools never qualify by unchanged identity" do
    for body <- [
          %{
            "messages" => [
              %{
                "content" => [
                  %{
                    "type" => "image_url",
                    "image_url" => %{"url" => "https://example.invalid/same.png"}
                  }
                ]
              }
            ]
          },
          %{"input" => [%{"type" => "input_file", "file_id" => "same-file"}]},
          %{"tools" => [%{"type" => "web_search"}]},
          %{"previous_response_id" => "same-response"},
          %{"messages" => [%{"role" => "tool", "content" => "ok"}]}
        ] do
      refute Request.cacheable?(body)
    end

    assert Request.cacheable?(%{"messages" => [%{"role" => "user", "content" => "hello"}]})
  end

  test "opaque Responses state, reasoning and tool responses bypass replay" do
    refute Request.replayable?(~s({"id":"resp-owned","output":[]}), :openai_responses)

    refute Request.replayable?(
             ~s({"content":[{"type":"thinking","thinking":"secret"}]}),
             :anthropic
           )

    refute Request.replayable?(~s({"choices":[{"message":{"tool_calls":[]}}]}), :openai_chat)
    refute Request.replayable?(~s({"content":[{"type":"text","text":"hello"}]}), :anthropic)

    assert Request.replayable?(
             ~s({"content":[{"type":"text","text":"hello"}],"stop_reason":"end_turn"}),
             :anthropic
           )
  end
end
