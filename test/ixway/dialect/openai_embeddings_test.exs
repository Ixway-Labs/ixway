defmodule Ixway.Dialect.OpenAIEmbeddingsTest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect
  alias Ixway.Dialect.OpenAIEmbeddings

  test "the label resolves to its own module, at the embeddings path" do
    assert Dialect.module!(:openai_embeddings) == OpenAIEmbeddings
    assert OpenAIEmbeddings.upstream_path(:embeddings) == "/v1/embeddings"
  end

  test "prompt tokens are the input; output is zero only beside a reported count" do
    body = ~s({"object":"list","data":[],"usage":{"prompt_tokens":8,"total_tokens":8}})

    assert {usage, %{"prompt_tokens" => 8, "total_tokens" => 8}} =
             OpenAIEmbeddings.extract_usage(false, 200, body)

    assert usage["input_tokens"] == 8
    assert usage["output_tokens"] == 0
    assert usage["cache_read_tokens"] == nil
  end

  test "a server that reports only total_tokens still states its input" do
    body = ~s({"data":[],"usage":{"total_tokens":12}})

    assert {%{"input_tokens" => 12, "output_tokens" => 0}, _} =
             OpenAIEmbeddings.extract_usage(false, 200, body)
  end

  test "absent or unusable usage stays unknown, never zero" do
    assert {nil, nil} = OpenAIEmbeddings.extract_usage(false, 200, ~s({"data":[]}))
    assert {nil, nil} = OpenAIEmbeddings.extract_usage(false, 200, "not json")
    assert {nil, nil} = OpenAIEmbeddings.extract_usage(false, 200, nil)

    assert {%{"input_tokens" => nil, "output_tokens" => nil}, _} =
             OpenAIEmbeddings.extract_usage(false, 200, ~s({"usage":{"prompt_tokens":null}}))
  end

  test "an error body carries no usage, and refusals use OpenAI's envelope" do
    error = ~s({"error":{"message":"x"},"usage":{"prompt_tokens":8}})
    assert {nil, nil} = OpenAIEmbeddings.extract_usage(false, 429, error)

    assert {404, %{"error" => %{"type" => "not_found_error", "param" => nil, "code" => nil}}} =
             OpenAIEmbeddings.error_body(:not_found_error, "nope", nil)
  end

  test "it never builds a chat request from an embeddings body" do
    assert {:error, :passthrough_only} =
             OpenAIEmbeddings.parse_request(%{"model" => "m", "input" => "hi"})
  end
end
