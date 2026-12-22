defmodule Ixway.LocalInference.DeploymentFactsTest do
  use ExUnit.Case, async: true
  alias Ixway.LocalInference.DeploymentFacts

  test "detected metadata stays separate from unavailable serving identity" do
    facts =
      DeploymentFacts.ollama(
        %{"digest" => String.duplicate("a", 64)},
        %{
          "template" => "private template text",
          "details" => %{"quantization_level" => "Q4_K_M"},
          "model_info" => %{"tiny.context_length" => 4096}
        },
        %{"version" => "fixture-v1"}
      )

    assert facts["artifact"]["provenance"] == "detected"
    assert facts["engine_version"]["value"] == "fixture-v1"
    assert facts["model_context_limit"]["value"] == 4096
    assert byte_size(facts["template"]["value"]) == 64
    refute inspect(facts) =~ "private template text"

    for field <- ~w(serving_context engine_build tokenizer parser adapter),
        do: assert(facts[field] == %{"value" => nil, "provenance" => "unknown"})

    refute DeploymentFacts.fingerprint(facts) ==
             DeploymentFacts.fingerprint(DeploymentFacts.unknown())
  end
end
