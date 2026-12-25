defmodule Ixway.Observe.ClassifyTest do
  @moduledoc """
  Request classification over the real corpus.

  Two things are being defended here.

  **That the robust signals carry the load.** The reference implementation
  classified almost entirely by matching English against system-prompt text and
  named that its most fragile heuristic. So the corpus is classified with the
  **phrase table empty**, and every verdict except compaction still lands — if
  a future change starts leaning on prose, these assertions fail.

  **That redaction is not mistaken for a finding.** The corpus is redacted, so
  no phrase can match and its compaction request classifies `:main`. That is
  asserted as the fixture's true behaviour, with the mechanism tested
  separately by injecting a phrase. Asserting `:compaction` against the fixture
  would be asserting a fiction.
  """

  use ExUnit.Case, async: false

  alias Ixway.Dialect.Responses
  alias Ixway.Observe.Classify
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  setup do
    original = Application.get_env(:ixway, Classify)

    on_exit(fn ->
      # Restoring `nil` would leave the key PRESENT with a nil value, which is
      # not the same as unset — delete it instead.
      if original,
        do: Application.put_env(:ixway, Classify, original),
        else: Application.delete_env(:ixway, Classify)
    end)

    :ok
  end

  defp put_phrases(phrases) do
    Application.put_env(:ixway, Classify, phrases: phrases)
  end

  defp classify(seq) do
    exchange = SessionFixture.exchange(@session, seq)

    Classify.classify(exchange.request, %{
      agent_id: exchange.meta["agent_id"],
      path: exchange.meta["path"]
    })
  end

  describe "the corpus, with the phrase table empty" do
    setup do
      put_phrases([])
      :ok
    end

    test "subagent traffic classifies from the asserted agent id, exactly" do
      # The strongest possible signal, and it does not read a word of prose.
      for seq <- [5, 6, 7, 8, 9] do
        assert %{class: :subagent, method: :asserted_agent, confidence: :exact} = classify(seq)
      end
    end

    test "the main loop is the default, and stays in the thread" do
      for seq <- [3, 4, 10, 11, 12, 13, 14] do
        assert %{class: :main, in_thread?: true} = classify(seq)
      end
    end

    test "utility one-shots classify structurally, not from their persona" do
      # 64 output tokens with no tools is not a conversation turn. These are
      # the calls that, charged naively, claimed 920k tokens for 36k of
      # unique content in one measured session.
      #
      # The 2.1.332 corpus contains no utility one-shots (2.1.220 sent three),
      # so the shape is a small synthetic envelope, not a recorded request.
      one_shot = %{
        "model" => "claude-haiku-4-5",
        "max_tokens" => 64,
        "stop_sequences" => ["\n\n"],
        "system" => [%{"type" => "text", "text" => "You write a short session title."}],
        "messages" => [
          %{"role" => "user", "content" => "Name this session."},
          %{"role" => "user", "content" => "Reply with the title only."}
        ]
      }

      assert %{
               class: :utility,
               subclass: :one_shot,
               method: :structural,
               confidence: :high,
               in_thread?: false
             } = Classify.classify(one_shot, %{path: "/v1/messages?beta=true"})
    end

    test "a one-token probe and a count_tokens call are both probes" do
      # Exchange 1 caps output at one token; a count_tokens call is a probe by
      # virtue of its endpoint rather than its shape. The 2.1.332 corpus has no
      # count_tokens call, so that half is a synthetic envelope.
      assert %{class: :utility, subclass: :probe, method: :structural} = classify(1)

      count_tokens = %{
        "model" => "claude-sonnet-5",
        "messages" => [%{"role" => "user", "content" => "count me"}]
      }

      assert %{class: :utility, subclass: :probe, method: :path, confidence: :exact} =
               Classify.classify(count_tokens, %{path: "/v1/messages/count_tokens?beta=true"})
    end

    test "a structured-output request is a utility call" do
      # output_config.format.type == "json_schema" means the caller wanted one
      # value back, not a turn. Robust to whatever the prompt says.
      assert %{class: :utility, subclass: :structured, method: :structural} = classify(2)
    end

    test "utility and probe requests are excluded from the thread" do
      for seq <- [1, 2] do
        refute classify(seq).in_thread?
      end
    end
  end

  describe "compaction" do
    test "does not classify on the redacted corpus, and that is honest" do
      # Redaction destroys prose by design. Exchange 15 IS a compaction in the
      # live session; here there is no signal, so it classifies :main. Its
      # system[0] cohort is identical to the main loop's, so the billing-header
      # cohort cannot label it either.
      put_phrases([])
      assert %{class: :main} = classify(15)
    end

    test "classifies when the phrase is present" do
      # The mechanism, tested against content we control rather than against a
      # fixture whose prose was deliberately destroyed.
      put_phrases(compaction: ["create a detailed summary"])

      body = %{
        "messages" => [
          %{"role" => "user", "content" => "Your task is to create a detailed summary of..."}
        ],
        "max_tokens" => 64_000,
        "tools" => [%{"name" => "Bash"}]
      }

      assert %{class: :compaction, method: :phrase, confidence: :high} =
               Classify.classify(body, %{})
    end

    test "is excluded from the thread but must still be given a home" do
      # It replaces the thread rather than continuing it. Exclusion here must
      # never mean disappearance downstream — its tokens are billed and have
      # to land somewhere in the tree.
      refute Classify.in_thread?(:compaction)
    end
  end

  describe "extraction identity (ADR-0030)" do
    test "a role-flagged key classifies ixway_extraction, exactly and structurally" do
      # The key role is operator-configured — never sniffed from prompt text,
      # the fragile-English-prefix lesson.
      body = %{"max_tokens" => 512, "messages" => [%{"role" => "user", "content" => "digest"}]}

      assert %{
               class: :ixway_extraction,
               method: :key_role,
               confidence: :exact,
               in_thread?: false
             } = Classify.classify(body, %{key_role: "extraction"})
    end

    test "holds without a body — no-capture deployments still terminate the loop" do
      # The structural signals live in bytes a no-capture deployment does not
      # keep; the key role is not one of them, so the iron rule cannot depend
      # on capture being on.
      assert %{class: :ixway_extraction, method: :key_role, confidence: :exact} =
               Classify.classify(nil, %{key_role: "extraction"})
    end

    test "the key role outranks every other signal, including an asserted agent" do
      # Whatever traffic rides a flagged key is extraction traffic: the
      # operator minted it for exactly one purpose, and any weaker reading
      # reopens the feedback loop.
      put_phrases(compaction: ["summary"])

      body = %{"max_tokens" => 1, "messages" => [%{"role" => "user", "content" => "summary"}]}

      assert %{class: :ixway_extraction} =
               Classify.classify(body, %{key_role: "extraction", agent_id: "agent-1"})
    end

    test "an ask key classifies ixway_ask, the third role value (ADR-0069)" do
      # Ask's loopback rides a `role: ask` key so its ledger rows are
      # tellable apart from the labeler's and the ladder's, and so the class
      # list `Ixway.Query.Model` reads grows the chip without a UI change.
      assert %{class: :ixway_ask, method: :key_role, confidence: :exact, in_thread?: false} =
               Classify.classify(nil, %{key_role: "ask"})

      assert "ixway_ask" in Classify.classes()
    end

    test "a role this classifier does not know stays unclassified rather than guessed" do
      # Future ixway call sites get new role values and their own classes
      # (ADR-0030); an unknown one must not silently read as extraction.
      body = %{"max_tokens" => 64_000, "tools" => [%{"name" => "Bash"}]}

      assert %{class: :main} = Classify.classify(body, %{key_role: "fingerprinting"})
    end

    test "is excluded from the thread" do
      refute Classify.in_thread?(:ixway_extraction)
    end
  end

  describe "the Responses dialect (Codex)" do
    setup do
      put_phrases([])
      :ok
    end

    test "a Codex-shaped Responses request is main-loop work, not a probe" do
      # The defect this covers: a Responses body states none of `tools`,
      # `system` or `messages` at the top level (ADR-0025), so the structural
      # read saw zero tools and no cap and filed every Codex turn
      # `{:utility, :probe}` — invisible to threading, accretion and turn
      # extraction. Measured on real traffic: 2 of 2 Responses requests
      # came back `utility | probe | structural | in_thread=false`.
      assert %{class: :main, in_thread?: true} = Classify.classify(codex_body(), %{})
    end

    test "the projection is the same one Blocks.walk/1 hashes" do
      # Two readers of "what sections does this body state" is the drift that
      # makes a `message_blocks -> content_blocks` foreign key fail. The tool
      # count in particular has to come from the flattened `additional_tools`
      # item, two levels deep.
      sections = Responses.block_sections(codex_body())

      assert sections["tools"] != []
      assert sections["messages"] != []
    end

    test "max_output_tokens is the output cap, so a one-token Responses call is a probe" do
      body = %{"model" => "m", "input" => "ping", "max_output_tokens" => 1}

      assert %{class: :utility, subclass: :probe, method: :structural} =
               Classify.classify(body, %{})
    end

    test "a tool-free Responses call under the one-shot cap is a one-shot" do
      body = %{"model" => "m", "input" => "summarize this", "max_output_tokens" => 64}

      assert %{class: :utility, subclass: :one_shot, method: :structural} =
               Classify.classify(body, %{})
    end

    test "compaction phrases still match through the projection" do
      put_phrases(compaction: ["create a detailed summary"])

      body = %{
        "model" => "m",
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "Your task is to create a detailed summary"}
            ]
          }
        ]
      }

      assert %{class: :compaction, method: :phrase} = Classify.classify(body, %{})
    end
  end

  describe "other dialects' spelling of the structural signals" do
    setup do
      put_phrases([])
      :ok
    end

    test "Responses text.format and Chat response_format json_schema are structured output" do
      # Codex's thread-title request: structured output, no tools, no cap.
      responses = %{
        "model" => "m",
        "input" => "name this thread",
        "text" => %{"format" => %{"type" => "json_schema", "name" => "title"}}
      }

      chat = %{
        "model" => "m",
        "messages" => [%{"role" => "user", "content" => "name this thread"}],
        "response_format" => %{"type" => "json_schema", "json_schema" => %{"name" => "title"}}
      }

      for body <- [responses, chat] do
        assert %{class: :utility, subclass: :structured, method: :structural, in_thread?: false} =
                 Classify.classify(body, %{})
      end
    end

    test "a schema beside tools is an agent step, not structured output, in every dialect" do
      # Codex `exec --output-schema` and the Agents SDK's `output_type` send
      # the schema on every step of the loop, with the full tool list.
      tool = %{"type" => "function", "name" => "shell", "parameters" => %{}}
      chat_tool = %{"type" => "function", "function" => %{"name" => "shell", "parameters" => %{}}}
      anthropic_tool = %{"name" => "shell", "input_schema" => %{}}

      responses = %{
        "model" => "m",
        "input" => "fix the build",
        "tools" => [tool],
        "text" => %{"format" => %{"type" => "json_schema", "name" => "result"}}
      }

      chat = %{
        "model" => "m",
        "messages" => [%{"role" => "user", "content" => "fix the build"}],
        "tools" => [chat_tool],
        "response_format" => %{"type" => "json_schema", "json_schema" => %{"name" => "result"}}
      }

      anthropic = %{
        "model" => "m",
        "max_tokens" => 32_000,
        "messages" => [%{"role" => "user", "content" => "fix the build"}],
        "tools" => [anthropic_tool],
        "output_config" => %{"format" => %{"type" => "json_schema"}}
      }

      for body <- [responses, chat, anthropic] do
        assert %{class: :main, in_thread?: true} = Classify.classify(body, %{})
      end

      tool_less = Map.delete(anthropic, "tools")
      assert %{class: :utility, subclass: :structured} = Classify.classify(tool_less, %{})
    end

    test "Gemini responseSchema and responseJsonSchema are structured output" do
      # A tool-less Gemini request with a response schema wants one value
      # back, as in the other three dialects. Both schema spellings count, in
      # camel and snake case.
      gemini = fn config ->
        %{
          "contents" => [%{"role" => "user", "parts" => [%{"text" => "name this thread"}]}],
          "generationConfig" => config
        }
      end

      schema = %{"type" => "object", "properties" => %{"title" => %{"type" => "string"}}}

      for config <- [
            %{"responseMimeType" => "application/json", "responseSchema" => schema},
            %{"responseMimeType" => "application/json", "responseJsonSchema" => schema},
            %{"response_mime_type" => "application/json", "response_schema" => schema},
            %{"responseMimeType" => "text/x.enum", "responseSchema" => %{"enum" => ["a", "b"]}}
          ] do
        assert %{class: :utility, subclass: :structured, method: :structural, in_thread?: false} =
                 Classify.classify(gemini.(config), %{})
      end

      assert %{class: :utility, subclass: :structured} =
               Classify.classify(
                 %{
                   "contents" => [%{"role" => "user", "parts" => [%{"text" => "hi"}]}],
                   "generation_config" => %{"response_json_schema" => schema}
                 },
                 %{}
               )

      # With tools it is an agent step, as in every other dialect.
      with_tools =
        Map.put(gemini.(%{"responseSchema" => schema}), "tools", [
          %{"functionDeclarations" => [%{"name" => "shell", "parameters" => %{}}]}
        ])

      assert %{class: :main, in_thread?: true} = Classify.classify(with_tools, %{})

      # JSON mode without a schema is not structured output, and an empty or
      # malformed schema does not crash or count.
      for config <- [
            %{"responseMimeType" => "application/json", "maxOutputTokens" => 4096},
            %{"responseSchema" => %{}, "maxOutputTokens" => 4096},
            %{"responseSchema" => "object", "maxOutputTokens" => 4096}
          ] do
        assert %{class: :main} = Classify.classify(gemini.(config), %{})
      end

      # A generationConfig that is not an object degrades to the uncapped,
      # tool-less first-turn reading: a probe.
      assert %{class: :utility, subclass: :probe} =
               Classify.classify(gemini.("x"), %{})

      # A one-token cap is still a probe first.
      assert %{class: :utility, subclass: :probe} =
               Classify.classify(
                 gemini.(%{"responseSchema" => schema, "maxOutputTokens" => 1}),
                 %{}
               )
    end

    test "a thinking probe capped at a one-shot's size stays a one-shot" do
      # oh-my-pi's check of a model's reasoning controls: one user message, no
      # tools, `max_completion_tokens: 1024`. Housekeeping, so the Sessions
      # list's housekeeping chip keeps hiding its session.
      probe = %{
        "model" => "m",
        "messages" => [%{"role" => "user", "content" => "Say ok."}],
        "max_completion_tokens" => 1024,
        "reasoning_effort" => "high"
      }

      assert %{class: :utility, subclass: :one_shot, in_thread?: false} =
               Classify.classify(probe, %{})
    end

    test "JSON mode is not a schema, and a malformed format does not crash" do
      json_mode = %{
        "model" => "m",
        "max_completion_tokens" => 4096,
        "messages" => [%{"role" => "user", "content" => "hi"}],
        "response_format" => %{"type" => "json_object"}
      }

      assert %{class: :main} = Classify.classify(json_mode, %{})

      for malformed <- [%{"text" => "verbose"}, %{"response_format" => "json_schema"}] do
        body =
          Map.merge(%{"model" => "m", "input" => "hi", "max_output_tokens" => 4096}, malformed)

        assert %{class: :main} = Classify.classify(body, %{})
      end
    end

    test "Chat's max_completion_tokens is the output cap" do
      chat = fn cap ->
        Classify.classify(
          %{
            "model" => "m",
            "messages" => [%{"role" => "user", "content" => "hi"}],
            "max_completion_tokens" => cap
          },
          %{}
        )
      end

      assert %{class: :utility, subclass: :probe, confidence: :high} = chat.(1)
      assert %{class: :utility, subclass: :one_shot} = chat.(256)
      assert %{class: :main, in_thread?: true} = chat.(4096)
    end

    test "a tool-less, uncapped chat is a turn once the model has replied in it" do
      turn_one = [%{"role" => "user", "content" => "a"}]

      later_turn =
        turn_one ++
          [%{"role" => "assistant", "content" => "b"}, %{"role" => "user", "content" => "c"}]

      assert %{class: :utility, subclass: :probe} =
               Classify.classify(%{"model" => "m", "messages" => turn_one}, %{})

      assert %{class: :main, method: :structural, in_thread?: true} =
               Classify.classify(%{"model" => "m", "messages" => later_turn}, %{})

      # The same history in the Responses dialect, through the projection.
      responses = %{
        "model" => "m",
        "input" => [
          %{"type" => "message", "role" => "user", "content" => "a"},
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "b"}]
          },
          %{"type" => "message", "role" => "user", "content" => "c"}
        ]
      }

      assert %{class: :main, in_thread?: true} = Classify.classify(responses, %{})
    end

    test "a Responses continuation of stored state has replied already" do
      continuation = fn extra ->
        Map.merge(
          %{
            "model" => "m",
            "store" => true,
            "input" => [%{"type" => "message", "role" => "user", "content" => "and then?"}]
          },
          extra
        )
      end

      assert %{class: :main, method: :structural, in_thread?: true} =
               Classify.classify(continuation.(%{"previous_response_id" => "resp_1"}), %{})

      # The opening request, and an empty, malformed or oversized id (one
      # settlement would not record), have no reply.
      for extra <- [
            %{},
            %{"previous_response_id" => ""},
            %{"previous_response_id" => 7},
            %{"previous_response_id" => String.duplicate("r", 300)}
          ] do
        assert %{class: :utility, subclass: :probe} =
                 Classify.classify(continuation.(extra), %{})
      end

      # The rules ahead of it still decide: a cap of one, a one-shot cap and
      # a schema answer for themselves.
      linked = %{"previous_response_id" => "resp_1"}

      assert %{class: :utility, subclass: :probe} =
               Classify.classify(continuation.(Map.put(linked, "max_output_tokens", 1)), %{})

      assert %{class: :utility, subclass: :one_shot} =
               Classify.classify(continuation.(Map.put(linked, "max_output_tokens", 256)), %{})

      schema = %{"text" => %{"format" => %{"type" => "json_schema", "schema" => %{}}}}

      assert %{class: :utility, subclass: :structured} =
               Classify.classify(continuation.(Map.merge(linked, schema)), %{})
    end

    test "an item reference is an earlier reply however its type is spelled" do
      turn = %{"role" => "user", "content" => "and then?"}
      body = fn items, extra -> Map.merge(%{"model" => "m", "input" => items}, extra) end

      for reference <- [
            %{"type" => "item_reference", "id" => "msg_1"},
            %{"id" => "msg_1"},
            %{"type" => nil, "id" => "msg_1"}
          ] do
        assert %{class: :main, method: :structural, in_thread?: true} =
                 Classify.classify(body.([turn, reference, turn], %{}), %{})

        # A reference in last place is not a reply already given.
        assert %{class: :utility, subclass: :probe} =
                 Classify.classify(body.([turn, reference], %{}), %{})

        # The rules ahead of an earlier reply answer as they did.
        schema = %{"text" => %{"format" => %{"type" => "json_schema", "schema" => %{}}}}

        for {extra, context, expected} <- [
              {%{"max_output_tokens" => 1}, %{}, {:utility, :probe, :structural}},
              {%{"max_output_tokens" => 256}, %{}, {:utility, :one_shot, :structural}},
              {%{"max_output_tokens" => 4096}, %{}, {:main, nil, :default}},
              {%{"tools" => [%{"type" => "function", "name" => "read"}]}, %{},
               {:main, nil, :default}},
              {schema, %{}, {:utility, :structured, :structural}},
              {%{}, %{agent_id: "helper"}, {:subagent, nil, :asserted_agent}},
              {%{}, %{key_role: "extraction"}, {:ixway_extraction, nil, :key_role}}
            ] do
          verdict = Classify.classify(body.([turn, reference, turn], extra), context)
          assert {verdict.class, verdict.subclass, verdict.method} == expected
        end
      end
    end

    test "no item reference takes a request out of compaction" do
      put_phrases(compaction: ["create a detailed summary"])
      user = &%{"role" => "user", "content" => &1}
      phrase = user.("Your task is to create a detailed summary")
      schema = %{"text" => %{"format" => %{"type" => "json_schema", "schema" => %{}}}}
      tools = %{"tools" => [%{"type" => "function", "name" => "read"}]}

      # The rule reads the phrase, not the intent: a message that only quotes it
      # in one of these positions is read as a compaction too, as it always was
      # in the first and last message.
      for reference <- [
            %{"type" => "item_reference", "id" => "msg_1"},
            %{"id" => "msg_1"},
            %{"type" => nil, "id" => "msg_1"}
          ],
          items <- [
            [reference, phrase, user.("go")],
            [user.("a"), phrase, reference],
            [reference, reference, phrase, user.("go")],
            [user.("a"), phrase, reference, reference],
            [user.("a"), reference, phrase]
          ],
          extra <- [
            %{},
            tools,
            schema,
            %{"max_output_tokens" => 1},
            %{"max_output_tokens" => 256},
            %{"max_output_tokens" => 4096}
          ] do
        body = Map.merge(%{"model" => "m", "input" => items}, extra)

        assert %{class: :compaction, method: :phrase, confidence: :high, in_thread?: false} =
                 Classify.classify(body, %{}),
               inspect(body)

        # The rules ahead of the phrase still answer first.
        assert %{class: :subagent} = Classify.classify(body, %{agent_id: "helper"})
        assert %{class: :ixway_ask} = Classify.classify(body, %{key_role: "ask"})
      end

      # A phrase in the middle of the conversation is still not a compaction.
      middle = %{"model" => "m", "input" => [user.("a"), phrase, user.("go")]}
      assert %{class: :utility, subclass: :probe} = Classify.classify(middle, %{})
    end

    test "an assistant prefill alone is not an earlier reply" do
      prefill = %{
        "model" => "m",
        "messages" => [
          %{"role" => "user", "content" => "a"},
          %{"role" => "assistant", "content" => "{"}
        ]
      }

      assert %{class: :utility, subclass: :probe} = Classify.classify(prefill, %{})
    end
  end

  describe "precedence" do
    test "an asserted subagent outranks every other signal" do
      put_phrases(compaction: ["summary"])

      body = %{"max_tokens" => 1, "messages" => [%{"role" => "user", "content" => "summary"}]}

      assert %{class: :subagent} = Classify.classify(body, %{agent_id: "agent-1"})
    end

    test "compaction outranks a structural utility read" do
      put_phrases(compaction: ["detailed summary"])

      body = %{
        "max_tokens" => 64,
        "messages" => [%{"role" => "user", "content" => "a detailed summary please"}]
      }

      assert %{class: :compaction} = Classify.classify(body, %{})
    end

    test "a count_tokens path outranks structure" do
      assert %{class: :utility, subclass: :probe, method: :path, confidence: :exact} =
               Classify.classify(%{"max_tokens" => 64_000, "tools" => [%{}, %{}]}, %{
                 path: "/v1/messages/count_tokens?beta=true"
               })
    end
  end

  describe "degenerate input" do
    test "a body that is not a map still classifies" do
      assert %{class: :main, confidence: :low} = Classify.classify(nil, %{})
    end
  end

  @codex_fixture "test/support/fixtures/codex_wire/codex_turn2_request.json"

  defp codex_body, do: @codex_fixture |> File.read!() |> Jason.decode!()
end
