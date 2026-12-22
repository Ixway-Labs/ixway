defmodule Ixway.Management.SchemaValidationSecurityTest do
  use ExUnit.Case, async: true

  # CVE-2026-117680: exhausting the regex budget must stop validation,
  # including when a combinator could otherwise invert a failed match.
  @pattern "^(?:(a+)+b|a+!)$"

  test "patternProperties cannot skip a matching key when its regex budget is exhausted" do
    schema = JSV.build!(%{"patternProperties" => %{@pattern => %{"type" => "integer"}}})

    assert {:ok, _} = JSV.validate(%{"aaa!" => 42}, schema)
    assert {:error, _} = JSV.validate(%{"aaa!" => "not an integer"}, schema)

    assert {:error, _} =
             JSV.validate(%{(String.duplicate("a", 20) <> "!") => "not an integer"}, schema)
  end

  test "not cannot turn an indeterminate pattern into accepted data" do
    schema = JSV.build!(%{"not" => %{"pattern" => @pattern}})

    assert {:ok, _} = JSV.validate("allowed", schema)
    assert {:error, _} = JSV.validate("aaa!", schema)
    assert {:error, _} = JSV.validate(String.duplicate("a", 20) <> "!", schema)
  end
end
