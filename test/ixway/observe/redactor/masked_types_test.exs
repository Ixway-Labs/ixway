defmodule Ixway.Observe.Redactor.MaskedTypesTest do
  @moduledoc """
  The report names provider words the redactor doesn't know. It is printed, so
  it must not reach into objects that belong to a tool or a user.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.Redactor.MaskedTypes

  test "an unknown type is reported where a protocol puts one" do
    assert MaskedTypes.request(%{"messages" => [%{"content" => [%{"type" => "hologram"}]}]}) ==
             [{"messages[].content[].type", "hologram"}]

    assert MaskedTypes.sse(~s(data: {"type":"response.teleported"}\n\n)) ==
             [{"type", "response.teleported"}]
  end

  test "nothing below an unlisted field is reported" do
    private = %{"type" => "divorce-papers", "alex_sample" => %{"type" => "HIV-positive"}}

    for body <- [
          %{"contents" => [%{"parts" => [%{"functionCall" => %{"args" => private}}]}]},
          %{
            "messages" => [%{"content" => [%{"type" => "text", "structuredContent" => private}]}]
          },
          %{"input" => [%{"type" => "function_call_output", "output" => %{"record" => private}}]},
          %{"messages" => [%{"content" => [%{"type" => "tool_use", "input" => private}]}]},
          %{"input" => [%{"type" => "function_call", "arguments" => private}]},
          %{"metadata" => private, "user" => private},
          %{"tools" => [%{"input_schema" => %{"enum" => [private], "default" => private}}]}
        ],
        do: assert(MaskedTypes.request(body) == [])
  end

  test "a name that isn't the protocol's never shows in a path" do
    usage = %{"usage" => %{"alex_sample" => %{"type" => "novel"}}}
    assert MaskedTypes.value(usage) == [{"usage.*.type", "novel"}]

    schema = %{"properties" => %{"alex_sample" => %{"type" => "novel"}}}

    assert MaskedTypes.request(%{"tools" => [%{"input_schema" => schema}]}) ==
             [{"tools[].input_schema.properties.*.type", "novel"}]
  end

  test "a type given as a list is reported, because it is masked" do
    assert MaskedTypes.value(%{"type" => ["text"]}) == [{"type[]", "text"}]
  end
end
