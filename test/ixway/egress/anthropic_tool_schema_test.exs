defmodule Ixway.Egress.AnthropicToolSchemaTest do
  use ExUnit.Case, async: true

  alias Ixway.Egress.ReqLLM, as: EgressReqLLM
  alias ReqLLM.Providers.Anthropic

  @schema %{
    "type" => "object",
    "properties" => %{
      "question" => %{"type" => "string"},
      "questions" => %{"type" => "array", "items" => %{"type" => "string"}}
    },
    "oneOf" => [
      %{"required" => ["question"]},
      %{"required" => ["questions"]}
    ],
    "additionalProperties" => false
  }

  test "Anthropic projects Lemieux's root oneOf without losing field schemas" do
    tool = %{"name" => "ask_user", "description" => "Ask the user", "input_schema" => @schema}

    [projected] = EgressReqLLM.project_tools([tool], :anthropic)

    assert projected.parameter_schema == Map.delete(@schema, "oneOf")
    assert projected.description =~ "exactly one of question or questions"

    [openai] = EgressReqLLM.project_tools([tool], :openai)
    assert openai.parameter_schema == @schema
    assert openai.description == "Ask the user"

    context = ReqLLM.Context.new([ReqLLM.Context.user("Test")])

    assert {:ok, request} =
             Anthropic.prepare_request(
               :chat,
               "anthropic:claude-opus-5-5",
               context,
               tools: [projected],
               api_key: "placeholder"
             )

    encoded = Anthropic.encode_body(request)
    [wire_tool] = encoded.options[:json][:tools]

    assert (wire_tool[:input_schema] || wire_tool["input_schema"]) ==
             Map.delete(@schema, "oneOf")
  end
end
