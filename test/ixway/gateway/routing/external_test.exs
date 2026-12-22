defmodule Ixway.Gateway.Routing.ExternalTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.External
  alias Ixway.Gateway.Routing.External.{Cache, TargetKey}
  alias Ixway.Gateway.Routing.External.Client.Stub
  alias Ixway.Security.Redact

  @backend_a %{backend: "ollama", model: "qwen3:4b"}
  @backend_b %{backend: "cloud", model: "claude-opus"}

  @candidates [@backend_a, @backend_b]

  @intent "ixway/auto"
  @route_id "switchyard/route"

  @advisory_opts [call: :advisory, route_id: @route_id]
  @inline_opts [call: :inline, client: Stub, route_id: @route_id]

  setup do
    Cache.reset()
    Stub.reset()

    on_exit(fn ->
      Cache.reset()
      Stub.reset()
    end)

    :ok
  end

  defp context(overrides \\ []) do
    Map.merge(
      %{
        requested_model: "ixway/auto",
        intent: %{name: @intent},
        constraints: %{},
        dialect: :anthropic,
        session_id: "sess-1",
        request: %{},
        parsed_body: %{"model" => "ixway/auto", "messages" => []},
        candidate_states: [],
        prices: fn -> %{} end
      },
      Map.new(overrides)
    )
  end

  defp decision_target(%{backend: backend, model: model}, extra \\ %{}) do
    Map.merge(
      %{
        target: TargetKey.slug(backend, model),
        model: model,
        format: "openai_chat",
        base_url: "http://up",
        extra_body: %{}
      },
      extra
    )
  end

  describe "validate_opts/1" do
    test "requires route_id" do
      assert {:error, message} = External.validate_opts(call: :advisory)
      assert message =~ "route_id"
    end

    test "rejects an empty route_id" do
      assert {:error, _message} = External.validate_opts(route_id: "")
    end

    test "accepts the minimal opts" do
      assert :ok = External.validate_opts(route_id: @route_id)
    end

    test "accepts the stage-router options consumed by the routes generator" do
      assert :ok =
               External.validate_opts(
                 route_id: @route_id,
                 confidence_threshold: 0.7,
                 picker: "capable_first"
               )
    end

    test "rejects invalid stage-router generator options" do
      assert {:error, threshold_message} =
               External.validate_opts(route_id: @route_id, confidence_threshold: 1.1)

      assert threshold_message =~ "confidence_threshold"

      assert {:error, picker_message} =
               External.validate_opts(route_id: @route_id, picker: "cheapest_first")

      assert picker_message =~ "picker"
    end

    test "rejects capable and efficient naming the same class" do
      assert {:error, message} =
               External.validate_opts(
                 route_id: @route_id,
                 capable: :standard,
                 efficient: :standard
               )

      assert message =~ "must name different classes"
    end

    test "rejects an unknown option" do
      assert {:error, message} = External.validate_opts(route_id: @route_id, bogus: 1)
      assert message =~ "bogus"
    end

    test "rejects a call mode outside :advisory/:inline" do
      assert {:error, _message} = External.validate_opts(route_id: @route_id, call: :eager)
    end

    test "rejects a client module that does not implement the Client behaviour" do
      assert {:error, message} = External.validate_opts(route_id: @route_id, client: String)
      assert message =~ "Client"
    end

    test "accepts a client module that does implement it" do
      assert :ok = External.validate_opts(route_id: @route_id, client: Stub)
    end
  end

  describe "advisory ranking" do
    test "a cache miss falls back to declared order with :no_cached_verdict" do
      assert {:ranked, ordered, replay} =
               External.rank(context(), @candidates, @advisory_opts)

      assert ordered == @candidates
      assert replay.strategy == "external"
      assert replay.verdict == :fallback
      assert replay.fallback == :no_cached_verdict
      assert replay.feature_values.call == "advisory"
    end

    test "a cache hit reorders the matched candidate to the head" do
      Cache.put("sess-1", @intent, @backend_b, :advisory)

      assert {:ranked, ordered, replay} =
               External.rank(context(), @candidates, @advisory_opts)

      assert ordered == [@backend_b, @backend_a]
      assert replay.verdict == :advisory_hit
      assert replay.fallback == nil
      assert replay.feature_values.source == :advisory
      assert is_integer(replay.feature_values.cache_age_ms)
      assert replay.scores == [%{target: @backend_b, score: 1.0}]
    end

    test "a cached target that no longer names a candidate falls back, declared order kept" do
      Cache.put("sess-1", @intent, %{backend: "gone", model: "retired"}, :advisory)

      assert {:ranked, ordered, replay} =
               External.rank(context(), @candidates, @advisory_opts)

      assert ordered == @candidates
      assert replay.verdict == :fallback
      assert replay.fallback == :target_not_in_candidates
    end

    test "does not share a cached verdict with a different session" do
      Cache.put("other-session", @intent, @backend_b, :advisory)

      assert {:ranked, ordered, replay} =
               External.rank(context(session_id: "sess-1"), @candidates, @advisory_opts)

      assert ordered == @candidates
      assert replay.fallback == :no_cached_verdict
    end

    test "a nil session_id falls back without touching the cache" do
      assert {:ranked, ordered, replay} =
               External.rank(context(session_id: nil), @candidates, @advisory_opts)

      assert ordered == @candidates
      assert replay.fallback == :no_session_id
    end

    test "a private key's request reads no cached verdict" do
      Cache.put("sess-1", @intent, @backend_b, :advisory)

      assert {:ranked, ordered, replay} =
               External.rank(context(task_signals: %{private: true}), @candidates, @advisory_opts)

      assert ordered == @candidates
      assert replay.fallback == :privacy_mode
      assert replay.feature_values.call == "advisory"
    end

    test "advisory mode never calls the configured client" do
      Cache.put("sess-1", @intent, @backend_b, :advisory)
      External.rank(context(), @candidates, @advisory_opts ++ [client: Stub])
      assert Stub.seen() == []
    end
  end

  describe "inline ranking" do
    test "never sends a private key's request to the router" do
      decision = %{selected: decision_target(@backend_b), fallbacks: [], response: nil}
      Process.put(:routing_external_stub_result, {:ok, decision})

      assert {:ranked, ordered, replay} =
               External.rank(context(task_signals: %{private: true}), @candidates, @inline_opts)

      assert ordered == @candidates
      assert replay.fallback == :privacy_mode
      assert replay.feature_values.call == "inline"
      assert Stub.seen() == []
    end

    test "matches decision.selected and reorders it to the head" do
      decision = %{selected: decision_target(@backend_b), fallbacks: [], response: nil}
      Process.put(:routing_external_stub_result, {:ok, decision})

      assert {:ranked, ordered, replay} =
               External.rank(context(), @candidates, @inline_opts)

      assert ordered == [@backend_b, @backend_a]
      assert replay.verdict == :inline_hit
      assert replay.feature_values.call == "inline"
    end

    test "falls through to the first matching fallback when selected does not match" do
      decision = %{
        selected: decision_target(%{backend: "gone", model: "retired"}),
        fallbacks: [decision_target(@backend_a)],
        response: nil
      }

      Process.put(:routing_external_stub_result, {:ok, decision})

      assert {:ranked, ordered, _replay} = External.rank(context(), @candidates, @inline_opts)
      assert ordered == [@backend_a, @backend_b]
    end

    test "no match in selected or any fallback falls back to declared order" do
      decision = %{
        selected: decision_target(%{backend: "gone", model: "retired"}),
        fallbacks: [decision_target(%{backend: "also-gone", model: "x"})],
        response: nil
      }

      Process.put(:routing_external_stub_result, {:ok, decision})

      assert {:ranked, ordered, replay} = External.rank(context(), @candidates, @inline_opts)
      assert ordered == @candidates
      assert replay.fallback == :no_candidate_matched
    end

    test "a client error falls back and records the reason" do
      Process.put(:routing_external_stub_result, {:error, :timeout})

      assert {:ranked, ordered, replay} = External.rank(context(), @candidates, @inline_opts)
      assert ordered == @candidates
      assert replay.fallback == {:client_error, :timeout}
    end

    test "an unmapped dialect falls back without ever calling the client" do
      assert {:ranked, ordered, replay} =
               External.rank(context(dialect: :unknown_dialect), @candidates, @inline_opts)

      assert ordered == @candidates
      assert replay.fallback == {:unmapped_dialect, :unknown_dialect}
      assert Stub.seen() == []
    end

    test "a nil dialect falls back without calling the client" do
      assert {:ranked, ordered, replay} =
               External.rank(context(dialect: nil), @candidates, @inline_opts)

      assert ordered == @candidates
      assert replay.fallback == {:unmapped_dialect, nil}
      assert Stub.seen() == []
    end

    test "rewrites 'model' to the intent's declared route_id before sending" do
      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(
        context(parsed_body: %{"model" => "claude-opus", "messages" => []}),
        @candidates,
        @inline_opts
      )

      assert [{_input_format, request, _opts}] = Stub.seen()
      assert request["model"] == @route_id
    end

    test "maps each ixway dialect to Switchyard's own input_format atom" do
      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      for {dialect, expected} <- [
            {:anthropic, :anthropic_messages},
            {:openai_chat, :openai_chat},
            {:responses, :openai_responses}
          ] do
        Stub.reset()
        External.rank(context(dialect: dialect), @candidates, @inline_opts)
        assert [{^expected, _request, _opts}] = Stub.seen()
      end
    end

    test "redaction strips an identifiable PII pattern before it reaches the client" do
      body = %{
        "model" => "ixway/auto",
        "system" => "The owner is owner@example.com",
        "messages" => [
          %{"role" => "user", "content" => "email me at person@example.com about the fix"}
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert [{_input_format, request, _opts}] = Stub.seen()
      [%{"content" => content}] = request["messages"]
      refute request["system"] =~ "owner@example.com"
      refute content =~ "person@example.com"
    end

    test "redaction never touches role, type, tool names, or ids" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "assistant",
            "content" => [
              %{
                "type" => "tool_use",
                "id" => "toolu_person@example.com",
                "name" => "Bash",
                "input" => %{"command" => "echo hi"}
              }
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert [{_input_format, request, _opts}] = Stub.seen()
      [%{"content" => [block]}] = request["messages"]
      assert block["id"] == "toolu_person@example.com"
      assert block["name"] == "Bash"
      assert block["type"] == "tool_use"
      assert block["input"] == %{"command" => "echo hi"}
    end

    test "redacts text blocks and nested tool_result content, leaving structure intact" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "user",
            "content" => [%{"type" => "text", "text" => "call 555-123-4567 please"}]
          },
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "tool_result",
                "tool_use_id" => "t1",
                "content" => "reach me at person@example.com"
              }
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert [{_input_format, request, _opts}] = Stub.seen()
      [text_message, tool_message] = request["messages"]

      refute hd(text_message["content"])["text"] =~ "555-123-4567"
      refute hd(tool_message["content"])["content"] =~ "person@example.com"
      assert hd(tool_message["content"])["tool_use_id"] == "t1"
    end

    test "redacts OpenAI tool arguments recursively while preserving protocol identifiers" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call_person@example.com",
                "type" => "function",
                "function" => %{
                  "name" => "lookup_customer",
                  "arguments" => Jason.encode!(%{"email" => "person@example.com"})
                }
              }
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(
        context(dialect: :openai_chat, parsed_body: body),
        @candidates,
        @inline_opts
      )

      assert [{:openai_chat, request, _opts}] = Stub.seen()
      [tool_call] = request["messages"] |> hd() |> Map.fetch!("tool_calls")

      assert tool_call["id"] == "call_person@example.com"
      assert tool_call["type"] == "function"
      assert tool_call["function"]["name"] == "lookup_customer"
      refute tool_call["function"]["arguments"] =~ "person@example.com"
    end

    test "redacts the real Responses instructions/input/tool shapes recursively" do
      body = %{
        "model" => "ixway/auto",
        "instructions" => "Email the result to owner@example.com",
        "metadata" => %{"user_id" => "person@example.com"},
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "Customer: person@example.com"}
            ]
          },
          %{
            "type" => "function_call",
            "id" => "fc_person@example.com",
            "call_id" => "call_person@example.com",
            "name" => "lookup_customer",
            "arguments" => Jason.encode!(%{"email" => "person@example.com"})
          },
          %{
            "type" => "function_call_output",
            "call_id" => "call_person@example.com",
            "output" => [
              %{
                "type" => "input_text",
                "text" => "The account belongs to owner@example.com"
              }
            ]
          }
        ],
        "tools" => [
          %{
            "type" => "function",
            "name" => "lookup_customer",
            "description" => "Looks up person@example.com",
            "parameters" => %{
              "type" => "object",
              "properties" => %{
                "email" => %{"type" => "string", "description" => "owner@example.com"}
              }
            }
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(dialect: :responses, parsed_body: body), @candidates, @inline_opts)

      assert [{:openai_responses, request, _opts}] = Stub.seen()
      [message, call, output] = request["input"]
      [tool] = request["tools"]

      refute request["instructions"] =~ "owner@example.com"
      assert request["metadata"]["user_id"] == "[PII:email]"
      refute hd(message["content"])["text"] =~ "person@example.com"
      refute call["arguments"] =~ "person@example.com"
      refute hd(output["output"])["text"] =~ "owner@example.com"
      refute tool["description"] =~ "person@example.com"

      refute tool["parameters"]["properties"]["email"]["description"] =~
               "owner@example.com"

      assert call["id"] == "fc_person@example.com"
      assert call["call_id"] == "call_person@example.com"
      assert call["name"] == "lookup_customer"
      assert tool["name"] == "lookup_customer"
      assert request["model"] == @route_id
    end

    test "redacts each string leaf independently across NUL seams" do
      samples = [
        "owner@example.com",
        "call +14155550123 or 555-123-4567",
        "escaped: \"person@example.com\"\\next\nline",
        "embedded NUL " <> <<0>> <> " person@example.com",
        "owner@",
        "example.com",
        "owner@" <> <<0>>,
        <<0>> <> "example.com",
        "Bearer abcdefghijklmnopqrstuvwxyz",
        "/Users/person/private",
        "owner@example.com",
        "owner@" <> <<0>>,
        <<0>> <> "example.com"
      ]

      body = %{
        "model" => "ixway/auto",
        "instructions" => Enum.at(samples, 0),
        "metadata" => %{
          "phone" => Enum.at(samples, 1),
          "escaped" => Enum.at(samples, 2),
          "nul" => Enum.at(samples, 3)
        },
        "input" => [
          %{"content" => Enum.at(samples, 4)},
          %{"content" => Enum.at(samples, 5)},
          %{
            "content" => [
              Enum.at(samples, 6),
              Enum.at(samples, 7),
              %{"text" => Enum.at(samples, 8)},
              %{"text" => Enum.at(samples, 9)},
              %{"text" => Enum.at(samples, 10)},
              %{"text" => Enum.at(samples, 11)},
              %{"text" => Enum.at(samples, 12)}
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(dialect: :responses, parsed_body: body), @candidates, @inline_opts)

      assert [{:openai_responses, request, _opts}] = Stub.seen()

      actual = [
        request["instructions"],
        request["metadata"]["phone"],
        request["metadata"]["escaped"],
        request["metadata"]["nul"],
        get_in(request, ["input", Access.at(0), "content"]),
        get_in(request, ["input", Access.at(1), "content"]),
        get_in(request, ["input", Access.at(2), "content", Access.at(0)]),
        get_in(request, ["input", Access.at(2), "content", Access.at(1)]),
        get_in(request, ["input", Access.at(2), "content", Access.at(2), "text"]),
        get_in(request, ["input", Access.at(2), "content", Access.at(3), "text"]),
        get_in(request, ["input", Access.at(2), "content", Access.at(4), "text"]),
        get_in(request, ["input", Access.at(2), "content", Access.at(5), "text"]),
        get_in(request, ["input", Access.at(2), "content", Access.at(6), "text"])
      ]

      assert actual == Enum.map(samples, &Redact.scrub/1)
      assert actual == Enum.map(samples, &Ixway.RedactLegacyOracle.scrub/1)
      assert Enum.at(actual, 4) == "owner@"
      assert Enum.at(actual, 5) == "example.com"
    end

    test "preserves identifiers and opaque payloads only in protocol-shaped objects" do
      pii = "person@example.com"
      audio = "AAECAwQF"
      inline_audio = "SU5MSU5FLUFVRElP"

      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "user",
            "metadata" => %{
              "id" => pii,
              "name" => pii,
              "model" => pii,
              "status" => pii,
              "signature" => pii
            },
            "content" => [
              %{"type" => "tool_use", "id" => "toolu_1", "name" => "Bash", "input" => pii},
              %{"type" => "base64", "data" => pii, "caption" => pii},
              %{"type" => "image", "url" => pii, "alt" => pii},
              %{"type" => "image_url", "image_url" => pii, "alt" => pii},
              %{"type" => "input_image", "image_url" => pii, "alt" => pii},
              %{"type" => "file", "file_data" => pii, "description" => pii},
              %{"type" => "input_file", "file_data" => pii, "description" => pii},
              %{
                "type" => "input_audio",
                "input_audio" => %{"data" => audio, "format" => "wav", "note" => pii},
                "transcript" => pii
              },
              %{
                "inlineData" => %{
                  "mimeType" => "audio/wav",
                  "data" => inline_audio,
                  "note" => pii
                },
                "description" => pii
              }
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert [{:anthropic_messages, request, _opts}] = Stub.seen()
      [message] = request["messages"]

      for field <- ~w(id name model status signature) do
        assert message["metadata"][field] == "[PII:email]"
      end

      [
        tool_use,
        base64,
        image,
        image_url,
        input_image,
        file,
        input_file,
        input_audio,
        inline_data
      ] =
        message["content"]

      assert tool_use["id"] == "toolu_1"
      assert tool_use["name"] == "Bash"
      assert tool_use["input"] == "[PII:email]"
      assert base64["data"] == pii
      assert image["url"] == pii
      assert image_url["image_url"] == pii
      assert input_image["image_url"] == pii
      assert file["file_data"] == pii
      assert input_file["file_data"] == pii

      assert input_audio["input_audio"] == %{
               "data" => audio,
               "format" => "wav",
               "note" => "[PII:email]"
             }

      assert inline_data["inlineData"] == %{
               "mimeType" => "audio/wav",
               "data" => inline_audio,
               "note" => "[PII:email]"
             }

      for {block, field} <- [
            {base64, "caption"},
            {image, "alt"},
            {image_url, "alt"},
            {input_image, "alt"},
            {file, "description"},
            {input_file, "description"},
            {input_audio, "transcript"},
            {inline_data, "description"}
          ] do
        assert block[field] == "[PII:email]"
      end
    end

    test "drops thinking blocks so their signatures cannot outlive their bytes" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "assistant",
            "content" => [
              %{
                "type" => "thinking",
                "thinking" => "owner@example.com",
                "signature" => "signature-for-original-thinking"
              },
              %{
                "type" => "redacted_thinking",
                "data" => "owner@example.com",
                "signature" => "another-signature"
              },
              %{"type" => "text", "text" => "contact owner@example.com"}
            ]
          }
        ]
      }

      Process.put(
        :routing_external_stub_result,
        {:ok, %{selected: decision_target(@backend_a), fallbacks: [], response: nil}}
      )

      External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert [{:anthropic_messages, request, _opts}] = Stub.seen()
      [%{"content" => [%{"type" => "text", "text" => text}]}] = request["messages"]
      assert text == "contact [PII:email]"
      refute inspect(request) =~ "signature-for-original-thinking"
      refute inspect(request) =~ "another-signature"
    end

    test "repeated leaves still count individually against the redaction budget" do
      repeated = String.duplicate("x", div(External.redaction_max_bytes(), 2) + 1)
      body = %{"input" => [repeated, repeated]}

      assert {:ranked, @candidates, replay} =
               External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert replay.fallback == :redaction_limit_exceeded
      assert Stub.seen() == []
    end

    test "falls back in declared order without calling the client when redaction exceeds its budget" do
      body = %{
        "model" => "ixway/auto",
        "messages" => [
          %{
            "role" => "user",
            "content" => String.duplicate("x", External.redaction_max_bytes() + 1)
          }
        ]
      }

      assert {:ranked, ordered, replay} =
               External.rank(context(parsed_body: body), @candidates, @inline_opts)

      assert ordered == @candidates
      assert replay.fallback == :redaction_limit_exceeded
      assert Stub.seen() == []
    end
  end
end
