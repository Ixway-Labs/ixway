defmodule Ixway.Gateway.Routing.External.TargetKeyTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.Routing.External.TargetKey

  test "joins backend id and model with a double underscore" do
    assert TargetKey.slug("ollama", "qwen3:4b") == "ollama__qwen3_4b"
  end

  test "replaces every character outside A-Za-z0-9_- with an underscore" do
    assert TargetKey.slug("openai:main", "gpt-4.1/turbo") == "openai_main__gpt-4_1_turbo"
  end

  test "leaves hyphens and underscores already present alone" do
    assert TargetKey.slug("local-ollama", "llama_3-70b") == "local-ollama__llama_3-70b"
  end

  test "two backends serving the same model name produce distinct slugs" do
    one = TargetKey.slug("ollama", "qwen3:4b")
    two = TargetKey.slug("vllm", "qwen3:4b")

    assert one != two
  end

  test "two different models on the same backend produce distinct slugs" do
    one = TargetKey.slug("ollama", "qwen3:4b")
    two = TargetKey.slug("ollama", "llama3:8b")

    assert one != two
  end
end
