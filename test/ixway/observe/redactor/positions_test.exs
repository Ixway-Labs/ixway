defmodule Ixway.Observe.Redactor.PositionsTest do
  @moduledoc """
  The redactor keeps a value only at a known position and with the expected
  type. Both halves run over the same synthetic documents, one per dialect:
  the documents hold nothing but protocol values, so they must come through
  unchanged, and no marker put anywhere in them may.
  """

  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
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
      "format" => %{"type" => "json_schema", "schema" => @schema}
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
      "json_schema" => %{"strict" => true, "schema" => @schema}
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
      }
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
    %{"type" => "error", "error" => %{"type" => "rate_limit_error"}},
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
      "type" => "response.output_item.added",
      "output_index" => 0,
      "item" => %{"type" => "message", "role" => "assistant", "status" => "in_progress"}
    }
  ]

  @requests [@anthropic_request, @chat_request, @responses_request]

  # Names and enums a tool's author chose are kept as written; see the module
  # documentation. Everything else must lose the marker.
  @authored ~w(required enum const)

  test "documents that hold only protocol values come through unchanged" do
    for request <- @requests do
      assert Redactor.request(request, @key) == request
      assert Redactor.request([request], @key) == [request]
      assert Redactor.value([request], @key) == [request]
    end

    for response <- @responses do
      assert Redactor.value(response, @key) == response
      assert Redactor.value([response], @key) == [response]
    end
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
    for id <- ["example-42", "call_morgan", "toolu_MorganExamplePerson", "call_1"] do
      [call, result] =
        Redactor.value(
          [
            %{"type" => "tool_use", "id" => id},
            %{"type" => "tool_result", "tool_use_id" => id}
          ],
          @key
        )

      refute call["id"] == id
      assert call["id"] == result["tool_use_id"]
    end
  end

  test "a caller's stop string is masked in the request and in the reply alike" do
    request = Redactor.request(%{"stop_sequences" => ["Morgan"]}, @key)
    reply = Redactor.value(%{"type" => "message", "stop_sequence" => "Morgan"}, @key)

    assert request["stop_sequences"] == [reply["stop_sequence"]]
    refute reply["stop_sequence"] == "Morgan"
  end

  test "token ids and logprob bytes are masked, because they spell out the text" do
    assert %{"input" => ids} = Redactor.request(%{"input" => [9906, 1917]}, @key)
    refute ids == [9906, 1917]
    assert Enum.map(ids, &length(Integer.digits(&1))) == [4, 4]

    choice = %{"index" => 0, "logprobs" => %{"content" => [%{"bytes" => [72, 105]}]}}

    assert %{"choices" => [%{"index" => 0, "logprobs" => %{"content" => [%{"bytes" => bytes}]}}]} =
             Redactor.value(%{"object" => "chat.completion", "choices" => [choice]}, @key)

    refute bytes == [72, 105]
  end

  @protocol ~w(type role id name tool_use_id signature model stop_reason media_type ttl index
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

  defp authored?(path), do: Enum.any?(path, &(&1 in @authored))

  # Positions whose number is a measurement or a setting stay as they are.
  defp measured?(path),
    do: path |> Enum.reverse() |> Enum.find(&is_binary/1) |> number_field?(path)

  defp number_field?(field, path) do
    "usage" in path or
      field in ~w(max_tokens max_completion_tokens max_output_tokens temperature budget_tokens value
                  max_uses minimum maximum maxItems maxLength minProperties index created created_at
                  sequence_number output_index)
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
