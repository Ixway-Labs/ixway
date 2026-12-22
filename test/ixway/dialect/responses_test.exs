defmodule Ixway.Dialect.ResponsesTest do
  use ExUnit.Case, async: true

  alias Ixway.Chat
  alias Ixway.Dialect.Responses
  alias Ixway.Dialect.SSE

  @fixture "test/support/fixtures/codex_wire/codex_turn2_request.json"

  defp codex_body, do: @fixture |> File.read!() |> Jason.decode!()

  describe "parse_request/1 over the synthetic Codex request fixture" do
    test "projects the input list into the Anthropic-shaped normalized struct" do
      assert {:ok, %Chat.Request{} = request} = Responses.parse_request(codex_body())

      assert request.model == "gpt-5-codex-stub"
      assert request.stream == true

      # Codex sends its instructions as developer-role messages inside
      # `input`, never as a top-level `instructions` field.
      assert is_binary(request.system)
      assert String.contains?(request.system, "Synthetic permissions notice")

      # `additional_tools` nests real tool definitions two levels deep,
      # under namespaces. Flattening is what makes them visible to
      # `Capability.required/1`.
      assert length(request.tools) == 9
      assert Enum.any?(request.tools, &(&1["name"] == "exec"))
      assert Enum.any?(request.tools, &(&1["name"] == "spawn_agent"))
    end

    test "the trailing tool round trip becomes tool_use / tool_result blocks" do
      {:ok, request} = Responses.parse_request(codex_body())

      assistant = Enum.find(request.messages, &(&1["role"] == "assistant"))

      assert %{"content" => [%{"type" => "tool_use", "id" => call_id, "name" => "shell"} = block]} =
               assistant

      assert block["input"] == %{"command" => ["echo", "ixway-tool-probe"]}

      tool_result =
        request.messages
        |> Enum.flat_map(&Map.get(&1, "content", []))
        |> Enum.find(&(&1["type"] == "tool_result"))

      assert tool_result["tool_use_id"] == call_id
      assert tool_result["content"] == "unsupported call: shell"
    end

    test "developer messages hoist to system; user messages stay messages" do
      {:ok, request} = Responses.parse_request(codex_body())

      assert Enum.all?(request.messages, &(&1["role"] in ["user", "assistant"]))
      refute Enum.any?(request.messages, &(&1["role"] == "developer"))

      # The *last* user-role message is the tool_result the function call
      # produced; the prompt is the last plain-text one before it.
      prompt =
        request.messages
        |> Enum.filter(
          &(&1["role"] == "user" and match?([%{"type" => "text"} | _], &1["content"]))
        )
        |> List.last()

      assert [%{"type" => "text", "text" => "Run the echo command."}] = prompt["content"]
    end

    test "unknown top-level fields ride verbatim in ext" do
      {:ok, request} = Responses.parse_request(codex_body())

      assert request.ext["prompt_cache_key"] == "00000000-0000-7000-8000-000000000001"
      assert request.ext["store"] == false
      assert request.ext["client_metadata"]["thread_id"]
      # Consumed fields must not be duplicated into ext.
      refute Map.has_key?(request.ext, "model")
      refute Map.has_key?(request.ext, "input")
    end

    test "max_output_tokens maps to max_tokens" do
      body = Map.put(codex_body(), "max_output_tokens", 4096)
      assert {:ok, %Chat.Request{max_tokens: 4096}} = Responses.parse_request(body)
    end

    test "a body with no input is rejected" do
      assert {:error, :invalid_request} = Responses.parse_request(%{"model" => "gpt-5.6-terra"})
      assert {:error, :invalid_request} = Responses.parse_request(%{"input" => []})
    end

    test "a plain string input is accepted — the SDK's shorthand form" do
      assert {:ok, request} = Responses.parse_request(%{"model" => "m", "input" => "hello"})

      assert [%{"role" => "user", "content" => [%{"type" => "text", "text" => "hello"}]}] =
               request.messages
    end

    test "top-level instructions become system when a plain SDK sends them" do
      body = %{"model" => "m", "input" => "hi", "instructions" => "be terse"}
      assert {:ok, %Chat.Request{system: "be terse"}} = Responses.parse_request(body)
    end
  end

  # The split over `input` accumulates each section reversed and rights it
  # once, because appending per item was quadratic in a list that carries the
  # whole conversation. Order is the property that buys, and nothing else here
  # pins it: a system string joined out of order is different instructions,
  # and a message list read back to front is a different conversation. Both
  # readers of the split get their own case — `parse_request/1` builds the
  # request the backend sees, `block_sections/1` the blocks the prefix graph
  # hashes, and they run the reduce separately.
  describe "section order" do
    defp interleaved_body do
      %{
        "model" => "gpt-5.6-terra",
        "input" => [
          %{
            "type" => "additional_tools",
            "tools" => [
              %{"tools" => [%{"name" => "alpha"}, %{"name" => "beta"}]},
              %{"tools" => [%{"name" => "gamma"}]}
            ]
          },
          developer("first"),
          user("one"),
          developer("second"),
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "two"}]
          },
          %{"type" => "additional_tools", "tools" => [%{"tools" => [%{"name" => "delta"}]}]},
          user("three")
        ]
      }
    end

    defp developer(text),
      do: %{
        "type" => "message",
        "role" => "developer",
        "content" => [%{"type" => "input_text", "text" => text}]
      }

    defp user(text),
      do: %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => text}]
      }

    test "parse_request/1 keeps tools, system, and messages in wire order" do
      assert {:ok, request} = Responses.parse_request(interleaved_body())

      # Namespaces flatten in order, and a second `additional_tools` item
      # appends after the first rather than jumping ahead of it.
      assert Enum.map(request.tools, & &1["name"]) == ~w(alpha beta gamma delta)
      assert request.system == "first\n\nsecond"
      assert Enum.map(request.messages, &hd(&1["content"])["text"]) == ~w(one two three)
    end

    test "block_sections/1 keeps the same order, one block per developer item" do
      sections = Responses.block_sections(interleaved_body())

      assert Enum.map(sections["tools"], & &1["name"]) == ~w(alpha beta gamma delta)

      # Not joined: ADR-0007 keeps each developer message its own block so a
      # turn that edits one leaves the rest of the prefix intact.
      assert sections["system"] == [
               %{"type" => "text", "text" => "first"},
               %{"type" => "text", "text" => "second"}
             ]

      assert Enum.map(sections["messages"], &hd(&1["content"])["text"]) == ~w(one two three)
    end
  end

  describe "a message without a type" do
    # `type` is optional on an input message, and the OpenAI documentation's
    # own examples omit it. Codex always sends one, so every other SDK
    # client's history reached a translated backend empty: the stream ended
    # in an error, or Ollama answered `[] is too short - 'messages'`.
    defp untyped_body do
      %{
        "model" => "glm-5.3",
        "input" => [
          %{"role" => "developer", "content" => "Be brief."},
          %{"role" => "user", "content" => "Is 391 prime?"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "No, 17 x 23."}]
          },
          %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "And 397?"}]}
        ]
      }
    end

    test "parse_request/1 reads it as the message it is" do
      assert {:ok, request} = Responses.parse_request(untyped_body())

      assert request.system == "Be brief."
      assert Enum.map(request.messages, & &1["role"]) == ~w(user assistant user)

      assert Enum.map(request.messages, &hd(&1["content"])["text"]) ==
               ["Is 391 prime?", "No, 17 x 23.", "And 397?"]
    end

    test "block_sections/1 walks it too" do
      sections = Responses.block_sections(untyped_body())

      assert sections["system"] == [%{"type" => "text", "text" => "Be brief."}]
      assert length(sections["messages"]) == 3
    end
  end

  describe "normalize_usage/1" do
    test "input_tokens includes cached tokens, like Chat Completions" do
      usage = %{
        "input_tokens" => 25_000,
        "input_tokens_details" => %{"cached_tokens" => 24_000},
        "output_tokens" => 40,
        "output_tokens_details" => %{"reasoning_tokens" => 30},
        "total_tokens" => 25_040
      }

      assert Responses.normalize_usage(usage) == %{
               "input_tokens" => 25_000,
               "output_tokens" => 40,
               "cache_read_tokens" => 24_000,
               "cache_write_tokens" => nil,
               "cache_write_5m_tokens" => nil,
               "cache_write_1h_tokens" => nil,
               "reasoning_tokens" => 30,
               "input_includes_cached" => true
             }
    end

    test "the ChatGPT backend's cache_write_tokens has no inferred TTL" do
      # Undocumented on the public Responses surface; observed live from
      # chatgpt.com/backend-api/codex on the first proxied `codex exec`.
      usage = %{
        "input_tokens" => 13_719,
        "input_tokens_details" => %{"cached_tokens" => 3840, "cache_write_tokens" => 512},
        "output_tokens" => 9,
        "total_tokens" => 13_728
      }

      normalized = Responses.normalize_usage(usage)

      assert normalized["cache_write_tokens"] == 512
      assert normalized["cache_write_5m_tokens"] == nil
      assert normalized["cache_write_1h_tokens"] == nil
      assert normalized["cache_read_tokens"] == 3840
    end

    test "absent cache details stay nil rather than becoming zero" do
      usage = %{"input_tokens" => 10, "output_tokens" => 2, "total_tokens" => 12}
      normalized = Responses.normalize_usage(usage)

      assert normalized["cache_read_tokens"] == nil
      assert normalized["reasoning_tokens"] == nil
      assert normalized["input_tokens"] == 10
    end
  end

  describe "extract_usage/3" do
    test "reads usage off the response.completed frame of a real stream" do
      sse = """
      event: response.created
      data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1","status":"in_progress"}}

      event: response.output_text.delta
      data: {"type":"response.output_text.delta","sequence_number":1,"delta":"hi"}

      event: response.completed
      data: {"type":"response.completed","sequence_number":2,"response":{"id":"resp_1","status":"completed","usage":{"input_tokens":25000,"input_tokens_details":{"cached_tokens":24000},"output_tokens":40,"output_tokens_details":{"reasoning_tokens":30},"total_tokens":25040}}}

      """

      assert {normalized, verbatim} = Responses.extract_usage(true, 200, sse)

      assert normalized["input_tokens"] == 25_000
      assert normalized["cache_read_tokens"] == 24_000
      assert normalized["reasoning_tokens"] == 30
      assert verbatim["total_tokens"] == 25_040
    end

    test "a stream that never completes yields no usage rather than zeros" do
      sse = """
      event: response.created
      data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1"}}

      """

      assert {nil, nil} = Responses.extract_usage(true, 200, sse)
    end

    test "response.incomplete still carries the usage that was spent" do
      sse = """
      event: response.incomplete
      data: {"type":"response.incomplete","response":{"id":"r","status":"incomplete","usage":{"input_tokens":7,"output_tokens":1,"total_tokens":8}}}

      """

      assert {%{"input_tokens" => 7}, _verbatim} = Responses.extract_usage(true, 200, sse)
    end

    test "non-streamed bodies read the top-level usage object" do
      body =
        ~s({"id":"resp_1","object":"response","status":"completed","usage":{"input_tokens":9,"output_tokens":3,"total_tokens":12}})

      assert {%{"input_tokens" => 9, "output_tokens" => 3}, %{"total_tokens" => 12}} =
               Responses.extract_usage(false, 200, body)
    end

    test "error statuses carry no usage" do
      assert {nil, nil} = Responses.extract_usage(false, 429, ~s({"usage":{"input_tokens":5}}))
      assert {nil, nil} = Responses.extract_usage(true, 500, "event: x\ndata: {}\n\n")
    end

    test "extract_usage_from_events shares the parse with settlement" do
      events =
        SSE.parse_json("""
        event: response.completed
        data: {"type":"response.completed","response":{"usage":{"input_tokens":4,"output_tokens":1,"total_tokens":5}}}

        """)

      assert {%{"input_tokens" => 4}, _} = Responses.extract_usage_from_events(200, events)
    end
  end

  describe "error_body/3" do
    test "uses the OpenAI error envelope, which the Responses API shares" do
      assert {401, body} = Responses.error_body(:authentication_error, "bad key", "req_1")

      assert body == %{
               "error" => %{
                 "message" => "bad key",
                 "type" => "authentication_error",
                 "param" => nil,
                 "code" => nil
               }
             }
    end

    test "overload maps to 503 so clients back off" do
      assert {503, _body} = Responses.error_body(:overloaded_error, "busy", nil)
    end
  end

  describe "upstream_path/1" do
    test "chat requests forward to /v1/responses" do
      assert Responses.upstream_path(:chat) == "/v1/responses"
    end
  end

  describe "MCP namespaces" do
    defp namespaced_body do
      %{
        "model" => "gpt-5.6-terra",
        "input" => [
          %{
            "type" => "additional_tools",
            "tools" => [
              %{
                "type" => "namespace",
                "name" => "mcp__github__",
                "tools" => [%{"type" => "function", "name" => "create_issue"}]
              },
              %{
                "type" => "namespace",
                "name" => "mcp__codex_apps__gmail",
                "tools" => [%{"type" => "function", "name" => "send"}]
              },
              %{
                "type" => "namespace",
                "name" => "collaboration",
                "tools" => [%{"type" => "function", "name" => "spawn_agent"}]
              }
            ]
          },
          user("go"),
          %{
            "type" => "function_call",
            "call_id" => "c1",
            "namespace" => "mcp__github__",
            "name" => "create_issue",
            "arguments" => "{}"
          },
          %{
            "type" => "function_call",
            "call_id" => "c2",
            "namespace" => "collaboration",
            "name" => "spawn_agent",
            "arguments" => "{}"
          },
          %{
            "type" => "custom_tool_call",
            "call_id" => "c3",
            "namespace" => "mcp__codex_apps__gmail",
            "name" => "send",
            "input" => "x"
          }
        ]
      }
    end

    test "block_sections/1 qualifies only mcp__ namespaces, definitions and calls alike" do
      sections = Responses.block_sections(namespaced_body())

      assert Enum.map(sections["tools"], & &1["name"]) ==
               ["mcp__github__create_issue", "mcp__codex_apps__gmail__send", "spawn_agent"]

      assert [_user, a, b, c] = sections["messages"]
      assert [%{"name" => "mcp__github__create_issue"}] = a["content"]
      assert [%{"name" => "spawn_agent"}] = b["content"]
      assert [%{"name" => "mcp__codex_apps__gmail__send"}] = c["content"]
    end

    test "non-mcp namespaces hash exactly as before" do
      body = namespaced_body()
      [spawn] = for %{"namespace" => "collaboration"} = item <- body["input"], do: item

      assert [%{"content" => [use]}] =
               Responses.block_sections(%{"input" => [spawn]})["messages"]

      assert use == %{"type" => "tool_use", "id" => "c2", "name" => "spawn_agent", "input" => %{}}
    end

    test "parse_request/1 keeps names as sent so egress and the harness agree" do
      assert {:ok, request} = Responses.parse_request(namespaced_body())

      assert Enum.map(request.tools, & &1["name"]) == ["create_issue", "send", "spawn_agent"]

      names =
        for %{"content" => [%{"type" => "tool_use", "name" => name}]} <- request.messages,
            do: name

      assert names == ["create_issue", "spawn_agent", "send"]
    end

    test "mcp_call history items are observed verbatim and skipped by translation" do
      item = %{
        "type" => "mcp_call",
        "id" => "mcp_1",
        "server_label" => "deepwiki",
        "name" => "ask",
        "arguments" => "{}",
        "output" => "ok",
        "error" => nil
      }

      body = %{"model" => "m", "input" => [user("hi"), item]}

      assert [_user, %{"role" => "assistant", "content" => [^item]}] =
               Responses.block_sections(body)["messages"]

      assert {:ok, request} = Responses.parse_request(body)
      assert length(request.messages) == 1
    end
  end

  describe "item_reference?/1" do
    test "a reference may name its type, omit it or send it as null" do
      assert Responses.item_reference?(%{"type" => "item_reference", "id" => "msg_1"})
      assert Responses.item_reference?(%{"id" => "msg_1"})
      assert Responses.item_reference?(%{"type" => nil, "id" => "msg_1"})
      assert Responses.item_reference?(%{"type" => nil, "id" => "msg_1", "role" => nil})
    end

    test "an item with a role or a type of its own is not one, whatever id it carries" do
      for item <- [
            %{"id" => "msg_1", "role" => "assistant", "content" => "Hello."},
            %{"id" => "msg_1", "type" => nil, "role" => "user", "content" => "Hello."},
            %{"id" => "msg_1", "type" => "message", "role" => "assistant", "content" => []},
            %{"id" => "rs_1", "type" => "reasoning", "summary" => []},
            %{"id" => "fc_1", "type" => "function_call", "call_id" => "call_1"},
            %{"id" => "ws_1", "type" => "web_search_call"},
            %{"id" => "new_1", "type" => "a_type_added_later"},
            %{"id" => 1},
            %{"id" => nil},
            %{},
            "msg_1",
            nil
          ] do
        refute Responses.item_reference?(item), inspect(item)
      end
    end
  end

  describe "hosted web search" do
    @search %{
      "type" => "web_search_call",
      "id" => "ws_1",
      "status" => "completed",
      "action" => %{"type" => "search", "query" => "ecto lateral join"}
    }

    test "web_search_call history items are observed verbatim and skipped by translation" do
      body = %{"model" => "m", "input" => [user("hi"), @search]}

      assert [_user, %{"role" => "assistant", "content" => [@search]}] =
               Responses.block_sections(body)["messages"]

      assert {:ok, request} = Responses.parse_request(body)
      assert length(request.messages) == 1
    end
  end
end
