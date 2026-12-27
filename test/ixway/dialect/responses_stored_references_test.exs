defmodule Ixway.Dialect.ResponsesStoredReferencesTest do
  use ExUnit.Case, async: true

  alias Ixway.Dialect.Responses
  alias Ixway.JSON.Object

  test "names every id the provider would look up, the responses first" do
    body = %{
      "previous_response_id" => "resp_1",
      "prompt_cache_options" => %{"mode" => "explicit", "comparison_response_id" => "resp_2"},
      "input" => [
        %{"type" => "item_reference", "id" => "typed"},
        %{"id" => "untyped"},
        %{"type" => nil, "id" => "null_type"},
        %{"type" => "reasoning", "id" => "reasoning", "summary" => []},
        %{"type" => "reasoning", "id" => "empty", "encrypted_content" => ""},
        %{"type" => "web_search_call", "id" => "search", "status" => "completed"},
        %{"type" => "image_generation_call", "id" => "image"},
        %{"type" => "message", "id" => "no_content", "role" => "assistant"},
        %{"type" => "mcp_approval_response", "id" => "own", "approval_request_id" => "approval"},
        %{"type" => "mcp_call", "id" => "mcp", "approval_request_id" => "approved"}
      ]
    }

    assert [
             {:previous_response_id, "resp_1"},
             {:comparison_response_id, "resp_2"} | items
           ] = Responses.stored_references(body)

    assert Enum.map(items, fn {:item, id} -> id end) ==
             ~w(typed untyped null_type reasoning empty search image no_content own approval mcp approved)
  end

  # OpenAI answers from its stored copy whatever content comes with the id.
  test "names the id of an item that carries content" do
    items = [
      %{"type" => "message", "id" => "text", "role" => "assistant", "content" => "Hi"},
      %{"type" => "message", "id" => "none", "role" => "assistant", "content" => []},
      %{"id" => "untyped", "role" => "assistant", "content" => []},
      %{"type" => "function_call", "id" => "call", "name" => "read", "arguments" => "{}"},
      %{"type" => "function_call_output", "id" => "output", "call_id" => "c", "output" => "ok"},
      %{"type" => "custom_tool_call", "id" => "custom", "name" => "patch", "input" => ""},
      %{"type" => "reasoning", "id" => "reasoning", "encrypted_content" => "opaque"},
      %{"type" => "compaction", "id" => "compaction", "encrypted_content" => "opaque"}
    ]

    assert Responses.stored_references(%{"input" => items}) ==
             for(item <- items, do: {:item, item["id"]})
  end

  test "names nothing in a history sent without ids" do
    body = %{
      "previous_response_id" => nil,
      "input" => [
        %{"type" => "message", "role" => "assistant", "content" => "Hi"},
        %{"id" => nil, "role" => "assistant", "content" => []},
        %{"type" => "function_call", "call_id" => "c", "name" => "read", "arguments" => "{}"},
        %{"type" => "function_call_output", "call_id" => "c", "output" => "ok"},
        %{"type" => "custom_tool_call", "call_id" => "d", "name" => "patch", "input" => "x"},
        %{"type" => "reasoning", "encrypted_content" => "opaque"},
        %{"role" => "user", "content" => "And then?"},
        "text"
      ]
    }

    assert Responses.stored_references(body) == []
    assert Responses.stored_references(%{"input" => "Hello"}) == []
    assert Responses.stored_references(%{}) == []
    assert Responses.stored_references(%{"prompt_cache_options" => "none", "input" => %{}}) == []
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
