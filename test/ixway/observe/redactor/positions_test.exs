defmodule Ixway.Observe.Redactor.PositionsTest do
  @moduledoc """
  The redactor keeps a value only at a known position and with the expected
  type. Both halves run over the same synthetic documents, one per dialect:
  the documents hold nothing but protocol values, so everything except their
  ids and signatures must come through unchanged, and no marker put anywhere
  in them may.
  """

  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.NetworkTargets
  alias Ixway.Observe.Redactor
  alias Ixway.SessionFixture

  @key String.duplicate("k", 32)
  @marker "Synthetic Person"
  @number 5_550_142_377
  @signature String.duplicate("AbCd0123", 12) <> "=="

  @schema %{
    "$schema" => "https://json-schema.org/draft/2020-12/schema",
    "type" => "object",
    "required" => ["when"],
    "additionalProperties" => false,
    "minProperties" => 1,
    "$defs" => %{"Day" => %{"type" => "string", "format" => "date"}},
    "properties" => %{
      "when" => %{"$ref" => "#/$defs/Day"},
      "count" => %{"type" => ["integer", "null"], "minimum" => 0, "maximum" => 9},
      "tags" => %{
        "type" => "array",
        "maxItems" => 3,
        "items" => %{"type" => "string", "enum" => ["fast", "safe"], "maxLength" => 8}
      },
      "either" => %{"anyOf" => [%{"const" => "on"}, %{"not" => %{"type" => "null"}}]}
    }
  }

  # A structured-output schema keeps no `enum` or `const`, so it holds neither.
  @output_schema put_in(@schema, ["properties"], %{
                   "when" => %{"$ref" => "#/$defs/Day"},
                   "either" => %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]}
                 })

  @anthropic_request %{
    "model" => "claude-sonnet-5",
    "max_tokens" => 32_000,
    "stream" => true,
    "temperature" => 0.5,
    "thinking" => %{"type" => "enabled", "budget_tokens" => 10_000, "display" => "updates"},
    "tool_choice" => %{"type" => "tool", "name" => "Bash", "disable_parallel_tool_use" => true},
    "context_management" => %{
      "edits" => [
        %{"type" => "clear_thinking_20251015", "keep" => "all"},
        %{
          "type" => "clear_tool_uses_20250919",
          "trigger" => %{"type" => "input_tokens", "value" => 30_000},
          "exclude_tools" => ["Read"]
        }
      ]
    },
    "output_config" => %{
      "effort" => "medium",
      "format" => %{"type" => "json_schema", "schema" => @output_schema}
    },
    "anthropic_version" => "2023-06-01",
    "anthropic_beta" => ["context-management-2025-06-27"],
    "service_tier" => "standard_only",
    "system" => [
      %{"type" => "text", "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}}
    ],
    "tools" => [
      %{"name" => "Bash", "input_schema" => @schema},
      %{"type" => "web_search_20250305", "name" => "web_search", "max_uses" => 4}
    ],
    "messages" => [
      %{"role" => "system", "output_config" => %{"effort" => "medium"}},
      %{
        "role" => "assistant",
        "content" => [
          %{"type" => "thinking", "signature" => @signature},
          %{
            "type" => "tool_use",
            "id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv",
            "name" => "Bash",
            "caller" => %{"type" => "direct"}
          }
        ]
      },
      %{
        "role" => "user",
        "content" => [
          %{
            "type" => "tool_result",
            "tool_use_id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv",
            "is_error" => false,
            "content" => [
              %{
                "type" => "image",
                "source" => %{"type" => "base64", "media_type" => "image/png"}
              },
              %{"type" => "tool_reference", "tool_name" => "Read"}
            ]
          },
          %{
            "type" => "document",
            "citations" => %{"enabled" => true},
            "source" => %{
              "type" => "content",
              "content" => [%{"type" => "text", "cache_control" => %{"type" => "ephemeral"}}]
            }
          }
        ]
      }
    ]
  }

  @chat_request %{
    "model" => "openai/gpt-oss-120b",
    "max_completion_tokens" => 900,
    "reasoning_effort" => "high",
    "tool_choice" => "auto",
    "stream_options" => %{"include_usage" => true},
    "response_format" => %{
      "type" => "json_schema",
      "json_schema" => %{"strict" => true, "schema" => @output_schema}
    },
    "tools" => [
      %{"type" => "function", "function" => %{"name" => "lookup", "parameters" => @schema}}
    ],
    "messages" => [
      %{"role" => "system"},
      %{
        "role" => "assistant",
        "content" => nil,
        "tool_calls" => [
          %{
            "id" => "call_0AbCdEfGhIjKlMnOpQrStUv",
            "type" => "function",
            "function" => %{"name" => "lookup"}
          }
        ]
      },
      %{"role" => "tool", "tool_call_id" => "call_0AbCdEfGhIjKlMnOpQrStUv"},
      %{"role" => "function", "name" => "lookup"}
    ]
  }

  @responses_request %{
    "model" => "gpt-5.6",
    "previous_response_id" => "resp_0123456789abcdef0123456789",
    "max_output_tokens" => 700,
    "reasoning" => %{"effort" => "low", "summary" => "auto"},
    "text" => %{"verbosity" => "low", "format" => %{"type" => "json_object"}},
    "tools" => [
      %{
        "type" => "namespace",
        "name" => "functions",
        "tools" => [
          %{"type" => "custom", "name" => "exec", "format" => %{"type" => "grammar"}},
          %{"type" => "function", "name" => "wait", "parameters" => @schema}
        ]
      },
      %{"type" => "web_search_2025_08_26"}
    ],
    "input" => [
      %{"type" => "message", "role" => "developer", "content" => [%{"type" => "input_text"}]},
      %{
        "type" => "function_call",
        "id" => "fc_0123456789abcdef0123456789",
        "call_id" => "call_0AbCdEfGhIjKlMnOpQrStUv",
        "name" => "exec",
        "status" => "completed"
      },
      %{
        "type" => "function_call_output",
        "call_id" => "call_0AbCdEfGhIjKlMnOpQrStUv",
        "output" => [%{"type" => "input_text"}]
      },
      %{"type" => "reasoning", "summary" => [%{"type" => "summary_text"}]}
    ]
  }

  @usage %{
    "input_tokens" => 80,
    "service_tier" => "standard",
    "cache_creation" => %{"ephemeral_5m_input_tokens" => 7}
  }

  @responses [
    %{
      "type" => "message",
      "id" => "msg_01AbCdEfGhIjKlMnOpQrStUv",
      "role" => "assistant",
      "model" => "claude-sonnet-5",
      "stop_reason" => "tool_use",
      "stop_sequence" => nil,
      "content" => [
        %{"type" => "tool_use", "id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv", "name" => "Bash"}
      ],
      "usage" => @usage
    },
    %{
      "type" => "message",
      "role" => "assistant",
      "stop_details" => %{"type" => "refusal"},
      "content" => [
        %{
          "type" => "web_search_tool_result",
          "tool_use_id" => "srvtoolu_01AbCdEfGhIjKlMnOpQrStUv",
          "content" => %{
            "type" => "web_search_tool_result_error",
            "error_code" => "max_uses_exceeded"
          }
        },
        %{
          "type" => "bash_code_execution_tool_result",
          "content" => %{
            "type" => "bash_code_execution_result",
            "return_code" => 0,
            "content" => [%{"type" => "bash_code_execution_output"}]
          }
        },
        %{
          "type" => "text_editor_code_execution_tool_result",
          "content" => %{"type" => "text_editor_code_execution_view_result"}
        },
        %{
          "type" => "tool_search_tool_result",
          "content" => %{
            "type" => "tool_search_tool_search_result",
            "tool_references" => [%{"type" => "tool_reference", "tool_name" => "Read"}]
          }
        },
        %{
          "type" => "text",
          "citations" => [
            %{"type" => "char_location", "document_index" => 0, "start_char_index" => 4},
            %{"type" => "web_search_result_location"}
          ]
        }
      ],
      "usage" => %{"iterations" => [%{"type" => "message", "model" => "claude-sonnet-5"}]}
    },
    %{
      "type" => "content_block_delta",
      "index" => 0,
      "delta" => %{"type" => "citations_delta", "citation" => %{"type" => "page_location"}}
    },
    %{"type" => "error", "error" => %{"type" => "rate_limit_error"}},
    %{"error" => %{"type" => "server_error", "code" => 429}},
    %{"type" => "message_delta", "delta" => %{"stop_reason" => "end_turn"}, "usage" => @usage},
    %{
      "type" => "content_block_delta",
      "index" => 1,
      "delta" => %{"type" => "signature_delta", "signature" => @signature}
    },
    %{
      "type" => "content_block_start",
      "index" => 0,
      "content_block" => %{
        "type" => "tool_use",
        "id" => "toolu_01AbCdEfGhIjKlMnOpQrStUv",
        "name" => "Bash"
      }
    },
    %{
      "id" => "chatcmpl-0AbCdEfGhIjKlMnOpQrStUv",
      "object" => "chat.completion.chunk",
      "created" => 1_764_115_200,
      "model" => "qwen3:8b",
      "choices" => [
        %{
          "index" => 0,
          "finish_reason" => "tool_calls",
          "delta" => %{
            "role" => "assistant",
            "tool_calls" => [
              %{"index" => 0, "type" => "function", "function" => %{"name" => "lookup"}}
            ]
          }
        }
      ],
      "usage" => @usage
    },
    %{
      "type" => "response.completed",
      "sequence_number" => 9,
      "response" => %{
        "id" => "resp_0123456789abcdef0123456789",
        "object" => "response",
        "created_at" => 1_764_115_200,
        "status" => "completed",
        "tool_choice" => "auto",
        "output" => [%{"type" => "function_call", "name" => "exec", "status" => "completed"}],
        "usage" => @usage
      }
    },
    %{
      "object" => "response",
      "output" => [
        %{
          "type" => "web_search_call",
          "status" => "completed",
          "action" => %{"type" => "search", "sources" => [%{"type" => "url"}]}
        },
        %{"type" => "computer_call", "action" => %{"type" => "click"}},
        %{"type" => "shell_call_output", "output" => [%{"outcome" => %{"type" => "exit"}}]},
        %{"type" => "code_interpreter_call", "outputs" => [%{"type" => "logs"}]},
        %{
          "type" => "message",
          "content" => [
            %{
              "type" => "output_text",
              "annotations" => [%{"type" => "url_citation", "start_index" => 3, "end_index" => 9}]
            }
          ]
        }
      ]
    },
    %{"type" => "response.mcp_call.completed", "output_index" => 1, "sequence_number" => 4},
    %{
      "type" => "response.output_item.added",
      "output_index" => 0,
      "item" => %{"type" => "message", "role" => "assistant", "status" => "in_progress"}
    }
  ]

  @requests [@anthropic_request, @chat_request, @responses_request]

  # Masked by design: always replaced, and compared by identity instead.
  @replaced ~w(id tool_use_id tool_call_id call_id previous_response_id signature)

  test "documents that hold only protocol values lose nothing but ids and signatures" do
    for request <- @requests do
      expected = without_opaque(request)
      assert request |> Redactor.request(@key) |> without_opaque() == expected
      assert [request] |> Redactor.request(@key) |> without_opaque() == [expected]
      assert [request] |> Redactor.value(@key) |> without_opaque() == [expected]
    end

    for response <- @responses do
      expected = without_opaque(response)
      assert response |> Redactor.value(@key) |> without_opaque() == expected
      assert [response] |> Redactor.value(@key) |> without_opaque() == [expected]
    end
  end

  test "ids and signatures are always replaced, one to one" do
    recorded =
      for session <- ~w(cc-2.1.332-content-bridge cc-2.1.332-subagent-compaction),
          exchange <- SessionFixture.load(session),
          do: exchange.request

    documents = @requests ++ @responses ++ recorded
    before = Enum.flat_map(documents, &opaque_values/1)
    # One walk for all of them: `value/2` takes a list of any kinds.
    masked = documents |> Redactor.value(@key) |> Enum.flat_map(&opaque_values/1)

    assert length(before) > 100 and length(masked) == length(before)
    pairs = before |> Enum.zip(masked) |> Enum.uniq()

    for {{field, original}, {field, replacement}} <- pairs do
      refute replacement == original
      assert byte_size(replacement) == byte_size(original)
    end

    assert length(pairs) == before |> Enum.uniq() |> length()
    assert length(pairs) == masked |> Enum.uniq() |> length()
  end

  test "recorded traffic keeps every protocol value the parsers dispatch on" do
    for session <- ~w(cc-2.1.332-content-bridge cc-2.1.332-subagent-compaction),
        exchange <- SessionFixture.load(session) do
      request = protocol_values(exchange.request)
      assert length(request) > 1
      assert exchange.request |> Redactor.request(@key) |> protocol_values() == request

      if exchange.meta["stream"] and exchange.response do
        events =
          &(&1 |> SSE.parse_json() |> Enum.map(fn event -> protocol_values(event.json) end))

        assert exchange.response |> Redactor.sse(@key) |> events.() == events.(exchange.response)
      end
    end
  end

  test "a marker in the place of any value is destroyed" do
    replacements = [
      @marker,
      @number,
      [@marker, @number],
      %{"name" => @marker, "id" => @marker, "type" => @marker, "role" => %{"content" => @marker}},
      # The shape of a real tool call, where no tool call belongs.
      %{"type" => @marker, "model" => @marker, "index" => @marker, "usage" => @marker}
    ]

    for {document, redact} <- documents(), replacement <- replacements do
      for path <- paths(document), not authored?(path) do
        redacted = document |> replace(path, replacement) |> redact.(@key) |> Jason.encode!()
        refute redacted =~ @marker, "marker survived at #{inspect(path)}"

        unless measured?(path),
          do: refute(redacted =~ "#{@number}", "number survived at #{inspect(path)}")
      end
    end
  end

  test "a marker added beside the known fields of any object is destroyed" do
    extra = %{
      "note" => @marker,
      "title" => @marker,
      "user" => %{"id" => @marker, "name" => @marker, "role" => %{"content" => @marker}},
      "phone" => @number
    }

    for {document, redact} <- documents(), path <- object_paths(document) do
      unless List.last(path) in ["properties", "$defs"] or "usage" in path do
        redacted = document |> replace(path, &Map.merge(&1, extra)) |> redact.(@key)
        json = Jason.encode!(redacted)
        refute json =~ @marker, "marker survived beside #{inspect(path)}"
        refute json =~ "#{@number}", "number survived beside #{inspect(path)}"
      end
    end
  end

  test "a name is kept only on a tool call" do
    kept = &Redactor.value(&1, @key)["name"]

    assert kept.(%{"type" => "tool_use", "name" => "Read"}) == "Read"
    refute kept.(%{"type" => "text", "name" => "Morgan"}) == "Morgan"
    refute kept.(%{"type" => "document", "name" => "Morgan"}) == "Morgan"

    assert %{"messages" => [%{"role" => "user", "name" => name}]} =
             Redactor.request(%{"messages" => [%{"role" => "user", "name" => "Morgan"}]}, @key)

    refute name == "Morgan"
  end

  test "readable or short ids are masked and still match each other" do
    for id <- [
          "example-42",
          "call_morgan",
          "toolu_1600ExampleStreetApt4",
          "call_4111111111111111",
          "call_15550142377000000",
          "call_alexsample19800101",
          "call_1"
        ] do
      [call, result] =
        Redactor.value(
          [
            %{"type" => "tool_use", "id" => id},
            %{"type" => "tool_result", "tool_use_id" => id}
          ],
          @key
        )

      refute call["id"] == id
      refute call["id"] =~ ~r/1600Example|4111111|1555014|alexsample|morgan/
      assert call["id"] == result["tool_use_id"]
    end
  end

  test "an id keeps the prefix that says who minted it, and nothing after it" do
    uuid = "00000000-0000-4000-8000-0000000000b2"

    for prefix <- ~w(msg_ toolu_ srvtoolu_ call_ resp_ chatcmpl- resp_ixway_ msg_ixway_
                     toolu_ixway_ msg_bdrk_ toolu_bdrk_ msg_vrtx_ toolu_vrtx_) do
      %{"id" => masked} = Redactor.value(%{"type" => "message", "id" => prefix <> uuid}, @key)
      assert String.starts_with?(masked, prefix)
      assert byte_size(masked) == byte_size(prefix <> uuid)
      refute masked =~ "0000"
    end

    %{"id" => unknown} = Redactor.value(%{"type" => "message", "id" => "alex_" <> uuid}, @key)
    refute unknown =~ "alex"
  end

  test "short ids stay distinct from each other" do
    ids = for index <- 0..199, do: "fc_ixway_#{index}"
    calls = for id <- ids, do: %{"type" => "function_call", "call_id" => id}
    masked = for call <- Redactor.value(calls, @key), do: call["call_id"]

    assert Enum.all?(masked, &String.starts_with?(&1, "fc_ixway_"))
    assert length(Enum.uniq(masked)) == 200
  end

  test "a signature is replaced whatever it looks like" do
    path = "home/alex-sample/projects/secret-merger-plan/notes-about-the-layoffs-in-march"

    for signature <- [path, @signature] do
      block = %{"type" => "thinking", "signature" => signature}
      %{"signature" => masked} = Redactor.value(block, @key)
      assert byte_size(masked) == byte_size(signature)
      refute masked == signature
      refute masked =~ "secret"
    end
  end

  describe "schemas" do
    @values %{
      "type" => "string",
      "enum" => ["Morgan Example", 4_155_550_123],
      "const" => "Morgan Example"
    }

    # Every keyword that holds another schema.
    defp nested(inner) do
      for wrap <- [
            &%{"properties" => %{"field" => &1}},
            &%{"patternProperties" => %{"field" => &1}},
            &%{"dependentSchemas" => %{"field" => &1}},
            &%{"$defs" => %{"field" => &1}},
            &%{"definitions" => %{"field" => &1}},
            &%{"items" => &1},
            &%{"prefixItems" => [&1]},
            &%{"allOf" => [&1]},
            &%{"anyOf" => [&1]},
            &%{"oneOf" => [&1]},
            &%{"not" => &1},
            &%{"if" => &1},
            &%{"then" => &1},
            &%{"else" => &1},
            &%{"contains" => &1},
            &%{"propertyNames" => &1},
            &%{"additionalProperties" => &1}
          ],
          do: wrap.(inner)
    end

    test "an output schema loses its enum and const values at every depth" do
      for schema <- [@values | nested(@values)] ++ Enum.flat_map(nested(@values), &nested/1),
          request <- [
            %{"response_format" => %{"json_schema" => %{"schema" => schema}}},
            %{"text" => %{"format" => %{"type" => "json_schema", "schema" => schema}}},
            %{"output_config" => %{"format" => %{"type" => "json_schema", "schema" => schema}}}
          ] do
        json = request |> Redactor.request(@key) |> Jason.encode!()
        refute json =~ ~r/Morgan|4155550123/
        assert json =~ ~s("type":"string")
      end
    end

    test "a tool's schema keeps them" do
      for schema <- [@values | nested(@values)] do
        request = %{"tools" => [%{"name" => "Read", "input_schema" => schema}]}
        assert Redactor.request(request, @key) == request
      end
    end

    test "$ref is kept only as a JSON pointer made of names" do
      ref = fn ref ->
        %{"tools" => [%{"input_schema" => redacted}]} =
          Redactor.request(%{"tools" => [%{"input_schema" => %{"$ref" => ref}}]}, @key)

        redacted["$ref"]
      end

      for kept <- ["#", "#/$defs/Day", "#/properties/when/items/0"],
          do: assert(ref.(kept) == kept)

      for masked <- [
            "#alex@example.com",
            "#/alex@example.com",
            "#/$defs/alex%40example.com",
            "#/$defs/alex sample",
            "https://example.com/alex",
            "#/$defs/a~2"
          ],
          do: refute(ref.(masked) =~ ~r/alex|a~2/)
    end

    test "a name that isn't a field name is masked alike wherever the schema repeats it" do
      for {name, pointer} <- [
            {"a1b2c3d4-0000-4000-8000-000000000000", "a1b2c3d4-0000-4000-8000-000000000000"},
            {"List<Alex>", "List<Alex>"},
            {"Alex Sample", "Alex%20Sample"},
            {"alex/a1b2~c3d4", "alex~1a1b2~0c3d4"}
          ],
          do: assert_masked_alike(name, pointer)
    end

    defp assert_masked_alike(name, pointer) do
      schema = %{
        "required" => [name],
        "$defs" => %{name => %{"type" => "string"}},
        "properties" => %{name => %{"$ref" => "#/$defs/" <> pointer}}
      }

      %{"tools" => [%{"input_schema" => redacted}]} =
        Redactor.request(%{"tools" => [%{"input_schema" => schema}]}, @key)

      assert %{"required" => [masked]} = redacted
      refute masked =~ ~r/a1b2|alex/i

      assert redacted["properties"] == %{masked => %{"$ref" => "#/$defs/" <> masked}}
      assert Map.keys(redacted["$defs"]) == [masked]
    end
  end

  test "a redacted hosted search still states the search it made" do
    call = %{"type" => "web_search_call", "action" => %{"type" => "search", "query" => "alex"}}
    redacted = Redactor.value(call, @key)

    assert [_target] = NetworkTargets.of_block("web_search_call", call)

    assert NetworkTargets.of_block("web_search_call", redacted) ==
             NetworkTargets.of_block("web_search_call", call)

    refute redacted["action"]["query"] == "alex"
  end

  test "current event names are recognized" do
    for name <- ~w(response.mcp_call.completed response.mcp_call_arguments.delta
                   response.mcp_list_tools.failed response.file_search_call.searching
                   response.code_interpreter_call.interpreting
                   response.code_interpreter_call_code.delta
                   response.image_generation_call.partial_image response.create) do
      assert Redactor.value(%{"type" => name}, @key) == %{"type" => name}
      assert Redactor.sse("event: #{name}\ndata: {}\n\n", @key) =~ "event: #{name}\n"
    end
  end

  test "an error code is kept as a small number or a known word" do
    code = &Redactor.value(%{"error" => %{"code" => &1}}, @key)["error"]["code"]

    for kept <- [429, 0, -32_602, "429", "rate_limit_exceeded"], do: assert(code.(kept) == kept)
    for masked <- [4_155_550_123, "4155550123", "Morgan"], do: refute(code.(masked) == masked)
  end

  test "a caller's stop string is masked in the request and in the reply alike" do
    request = Redactor.request(%{"stop_sequences" => ["Morgan"]}, @key)
    reply = Redactor.value(%{"type" => "message", "stop_sequence" => "Morgan"}, @key)

    assert request["stop_sequences"] == [reply["stop_sequence"]]
    refute reply["stop_sequence"] == "Morgan"
  end

  test "token ids and token bytes are masked, because they spell out the text" do
    assert %{"input" => ids} = Redactor.request(%{"input" => [9906, 1917]}, @key)
    refute ids == [9906, 1917]
    assert Enum.map(ids, &length(Integer.digits(&1))) == [4, 4]

    # A provider's own name for them. Log probabilities are left out altogether.
    choice = %{"index" => 0, "tokens" => [%{"bytes" => [72, 105]}]}

    assert %{"choices" => [%{"index" => 0, "tokens" => [%{"bytes" => bytes}]}]} =
             Redactor.value(%{"object" => "chat.completion", "choices" => [choice]}, @key)

    refute bytes == [72, 105]
  end

  test "a tool call's arguments are masked as the JSON they hold" do
    call = &%{"type" => "function_call", "name" => "read", "arguments" => &1}
    masked = &hd(Redactor.request(%{"input" => [call.(&1)]}, @key)["input"])["arguments"]

    arguments = %{"path" => "Morgan", "type" => "function", "deep" => [%{"id" => "call_Morgan"}]}

    assert %{"path" => path, "type" => type, "deep" => [%{"id" => id}]} =
             arguments |> Jason.encode!() |> masked.() |> Jason.decode!()

    # A protocol word means nothing in there, and neither does an id's prefix.
    refute type == "function"
    refute id =~ "call_"
    refute path == "Morgan"

    # Some servers send the object itself. It says the same.
    assert %{"path" => ^path, "type" => ^type} = masked.(arguments)

    for other <- ["Morgan", ~s("Morgan"), ~s({"path":"Mor), "415", "", "true"],
        do: assert(masked.(other) == Redactor.text(other, @key))
  end

  test "an object that only looks like a call is masked as the content it is" do
    arguments = ~s({"Morgan":1})
    call = %{"type" => "function_call", "name" => "read", "arguments" => arguments}
    chat = %{"tool_calls" => [%{"function" => %{"name" => "read", "arguments" => arguments}}]}

    looks_like = [
      call,
      chat,
      %{"content" => [call]},
      %{"function_call" => call},
      %{"summary" => [call]},
      %{"tool_references" => [call]},
      %{"type" => "document", "source" => %{"type" => "content", "content" => [call]}}
    ]

    for looks <- looks_like,
        message <- [
          %{"type" => "function_call_output", "call_id" => "call_1", "summary" => [looks]},
          %{"type" => "function_call_output", "call_id" => "call_1", "output" => [looks]},
          %{"type" => "function_call_output", "call_id" => "call_1", "output" => looks},
          %{"type" => "mcp_call", "name" => "read", "output" => looks},
          %{"role" => "tool", "content" => [looks]},
          %{"role" => "user", "tool_call_id" => "call_1", "content" => [looks]},
          %{"call_id" => "call_1", "type" => nil, "content" => looks},
          %{"role" => "user", "content" => [%{"tool_use_id" => "toolu_1", "content" => [looks]}]},
          %{"role" => "user", "content" => [%{"type" => "tool_result", "content" => [looks]}]},
          %{"type" => "mcp_tool_result", "content" => looks},
          %{"type" => "a_result_added_later", "content" => [looks]}
        ] do
      for field <- ["input", "messages"] do
        masked = Redactor.request(%{field => [message]}, @key)
        refute inspect(masked) =~ "Morgan", inspect(message)
      end
    end

    choice = %{"type" => "function", "function" => %{"name" => "read", "arguments" => arguments}}
    masked = Redactor.request(%{"tool_choice" => choice}, @key)
    assert %{"tool_choice" => %{"function" => %{"name" => "read"}}} = masked
    refute inspect(masked) =~ "Morgan"
  end

  test "a tool result keeps its own protocol values" do
    result = %{
      "type" => "tool_result",
      "tool_use_id" => "toolu_1",
      "content" => [
        %{"type" => "tool_reference", "tool_name" => "read"},
        %{"type" => "image", "source" => %{"type" => "base64", "media_type" => "image/png"}}
      ]
    }

    assert %{"messages" => [%{"content" => [%{"type" => "tool_result", "content" => content}]}]} =
             Redactor.request(%{"messages" => [%{"role" => "user", "content" => [result]}]}, @key)

    assert content == result["content"]
  end

  test "arguments are read as JSON only where a tool call has them" do
    arguments = ~s({"path":"Morgan"})
    elsewhere = %{"type" => "input_text", "arguments" => arguments}
    masked = Redactor.request(%{"input" => [elsewhere], "arguments" => arguments}, @key)

    assert masked["arguments"] == Redactor.text(arguments, @key)
    assert hd(masked["input"])["arguments"] == Redactor.text(arguments, @key)
  end

  @protocol ~w(type role name model stop_reason media_type ttl index
               budget_tokens max_tokens input_tokens output_tokens required enum)

  # Scalars and lists under protocol keys, outside tool input.
  defp protocol_values(map) when is_map(map) do
    Enum.flat_map(Map.delete(map, "input"), fn
      {field, value} when field in @protocol and not is_map(value) -> [{field, value}]
      {_field, inner} -> protocol_values(inner)
    end)
  end

  defp protocol_values(list) when is_list(list), do: Enum.flat_map(list, &protocol_values/1)
  defp protocol_values(_leaf), do: []

  defp documents do
    Enum.map(@requests, &{&1, fn body, key -> Redactor.request(body, key) end}) ++
      Enum.map(@responses, &{&1, fn body, key -> Redactor.value(body, key) end})
  end

  # Names a schema's author chose are kept, and in a tool's schema so are its
  # `enum` and `const` values. Everything else must lose the marker.
  defp authored?(path),
    do: "required" in path or ("tools" in path and Enum.any?(path, &(&1 in ~w(enum const))))

  defp without_opaque(map) when is_map(map) do
    Map.new(map, fn {field, inner} ->
      {field, if(field in @replaced, do: :opaque, else: without_opaque(inner))}
    end)
  end

  defp without_opaque(list) when is_list(list), do: Enum.map(list, &without_opaque/1)
  defp without_opaque(leaf), do: leaf

  # Outside tool input and schemas, where these names are content.
  defp opaque_values(map) when is_map(map) do
    Enum.flat_map(Map.drop(map, ["input_schema", "metadata"]), fn
      {field, value} when field in @replaced and is_binary(value) -> [{field, value}]
      {"input", input} when is_map(input) -> []
      {_field, inner} -> opaque_values(inner)
    end)
  end

  defp opaque_values(list) when is_list(list), do: Enum.flat_map(list, &opaque_values/1)
  defp opaque_values(_leaf), do: []

  # Positions whose number is a measurement or a setting stay as they are.
  defp measured?(path),
    do: path |> Enum.reverse() |> Enum.find(&is_binary/1) |> number_field?(path)

  defp number_field?(field, path) do
    "usage" in path or
      field in ~w(max_tokens max_completion_tokens max_output_tokens temperature budget_tokens value
                  max_uses minimum maximum maxItems maxLength minProperties index created created_at
                  sequence_number output_index return_code document_index start_char_index
                  start_index end_index)
  end

  # Every path below the root, as a list of keys and list positions.
  defp paths(map) when is_map(map),
    do: Enum.flat_map(map, fn {field, inner} -> below(field, inner) end)

  defp paths(list) when is_list(list) do
    list |> Enum.with_index() |> Enum.flat_map(fn {inner, at} -> below(at, inner) end)
  end

  defp paths(_leaf), do: []

  defp below(step, inner), do: [[step] | Enum.map(paths(inner), &[step | &1])]

  defp object_paths(document),
    do: [[] | Enum.filter(paths(document), &is_map(value_at(document, &1)))]

  defp value_at(value, []), do: value
  defp value_at(map, [field | rest]) when is_map(map), do: value_at(map[field], rest)
  defp value_at(list, [at | rest]), do: list |> Enum.at(at) |> value_at(rest)

  defp replace(value, [], fun) when is_function(fun), do: fun.(value)
  defp replace(_value, [], replacement), do: replacement

  defp replace(map, [field | rest], new) when is_map(map),
    do: Map.update!(map, field, &replace(&1, rest, new))

  defp replace(list, [at | rest], new), do: List.update_at(list, at, &replace(&1, rest, new))
end
