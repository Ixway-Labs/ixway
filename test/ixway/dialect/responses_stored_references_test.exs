defmodule Ixway.Dialect.ResponsesStoredReferencesTest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Responses
  alias Ixway.JSON.Object

  test "names every id the provider would look up, the parent response first" do
    body = %{
      "previous_response_id" => "resp_1",
      "input" => [
        %{"type" => "item_reference", "id" => "typed"},
        %{"id" => "untyped"},
        %{"type" => nil, "id" => "null_type"},
        %{"type" => "reasoning", "id" => "reasoning", "summary" => []},
        %{"type" => "reasoning", "id" => "empty", "encrypted_content" => ""},
        %{"type" => "web_search_call", "id" => "search", "status" => "completed"},
        %{"type" => "image_generation_call", "id" => "image"},
        %{"type" => "message", "id" => "no_content", "role" => "assistant"},
        %{"type" => "mcp_approval_response", "approval_request_id" => "approval"}
      ]
    }

    assert [{:previous_response_id, "resp_1"} | items] = Responses.stored_references(body)

    assert Enum.map(items, fn {:item, id} -> id end) ==
             ~w(typed untyped null_type reasoning empty search image no_content approval)
  end

  test "leaves out items that carry their content" do
    body = %{
      "previous_response_id" => nil,
      "input" => [
        %{"type" => "message", "id" => "m1", "role" => "assistant", "content" => "Hi"},
        %{"id" => "m2", "role" => "assistant", "content" => []},
        %{"type" => "function_call", "id" => "f1", "name" => "read", "arguments" => "{}"},
        %{"type" => "function_call_output", "id" => "f2", "call_id" => "c", "output" => "ok"},
        %{"type" => "custom_tool_call", "id" => "t1", "name" => "patch", "input" => "x"},
        %{"type" => "reasoning", "id" => "r1", "encrypted_content" => "opaque"},
        %{"role" => "user", "content" => "And then?"},
        "text"
      ]
    }

    assert Responses.stored_references(body) == []
    assert Responses.stored_references(%{"input" => "Hello"}) == []
    assert Responses.stored_references(%{}) == []
  end

  describe "decode_readings/1" do
    test "a body without duplicate members has one reading" do
      body = ~s({"a": 1, "b": {"a": null, "c": [{"a": 2}, {}]}})
      assert Object.decode_readings(body) == {:ok, Jason.decode!(body), nil}
    end

    test "duplicates at any depth give the first and the last value" do
      assert Object.decode_readings(~s({"id": 1, "id": 2})) ==
               {:ok, %{"id" => 1}, %{"id" => 2}}

      assert Object.decode_readings(~s({"input": [{"id": "a", "id": "b"}]})) ==
               {:ok, %{"input" => [%{"id" => "a"}]}, %{"input" => [%{"id" => "b"}]}}
    end

    test "invalid documents are refused, with or without duplicates" do
      for body <- ["", "[]", "{", ~s({"a": 1} x), ~s({"a": 1, "a": 2)],
          do: assert(Object.decode_readings(body) == {:error, :invalid_json})
    end
  end
end
