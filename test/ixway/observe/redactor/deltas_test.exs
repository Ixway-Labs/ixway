defmodule Ixway.Observe.Redactor.DeltasTest do
  @moduledoc """
  A stream sends one text in many pieces. Masking each piece alone gives equal
  pieces equal filler, which says where a common word sits, and leaves a tool
  call's arguments that no longer join into JSON. Every piece therefore has to
  come from masking the whole text, in Chat Completions and Responses as in
  Anthropic Messages.
  """
  use ExUnit.Case, async: true

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Redactor

  @key String.duplicate("k", 32)
  @arguments [~s({"path":), ~s("notes/morgan.txt"), ~s(,"depth":3), "}"]

  defp stream(events) do
    Enum.map_join(events, fn
      raw when is_binary(raw) -> "data: #{raw}\n\n"
      %{"type" => type} = event -> "event: #{type}\ndata: #{Jason.encode!(event)}\n\n"
      event -> "data: #{Jason.encode!(event)}\n\n"
    end)
  end

  defp redact(events), do: events |> stream() |> Redactor.sse(@key)
  defp redacted(events), do: events |> redact() |> SSE.parse_json() |> Enum.map(& &1.json)

  defp chunk(choices) when is_list(choices),
    do: %{"id" => "chatcmpl-1", "object" => "chat.completion.chunk", "choices" => choices}

  defp chunk(delta), do: chunk([%{"index" => 0, "delta" => delta}])

  defp call(index, fields), do: %{"tool_calls" => [Map.put(fields, "index", index)]}
  defp arguments(text), do: %{"function" => %{"arguments" => text}}

  defp event(type, fields), do: Map.put(fields, "type", type)

  defp delta(type, text, fields \\ %{}),
    do:
      event(
        type,
        Map.merge(%{"output_index" => 0, "content_index" => 0, "delta" => text}, fields)
      )

  defp pieces(events, path), do: events |> Enum.map(&get_in(&1, path)) |> Enum.reject(&is_nil/1)
  defp content, do: ["choices", Access.at(0), "delta", "content"]

  defp call_arguments,
    do: ["choices", Access.at(0), "delta", "tool_calls", Access.at(0), "function", "arguments"]

  describe "Chat Completions" do
    test "equal deltas get different filler, and join to the masked reply" do
      texts = List.duplicate("again ", 6)
      masked = texts |> Enum.map(&chunk(%{"content" => &1})) |> redacted() |> pieces(content())

      assert Enum.map(masked, &byte_size/1) == Enum.map(texts, &byte_size/1)
      assert Enum.uniq(masked) == masked
      # What the next request replays, and what the same reply is unstreamed.
      assert Enum.join(masked) == Redactor.text(Enum.join(texts), @key)
    end

    test "streamed arguments join into JSON again, as the next request replays them" do
      masked =
        [
          chunk(
            call(0, %{"id" => "call_1", "function" => %{"name" => "read", "arguments" => ""}})
          )
        ]
        |> Enum.concat(Enum.map(@arguments, &chunk(call(0, arguments(&1)))))
        |> redacted()
        |> pieces(call_arguments())

      assert length(masked) == 5
      joined = Enum.join(masked)
      assert %{"path" => path, "depth" => depth} = Jason.decode!(joined)
      refute path =~ "morgan"
      assert is_integer(depth)

      replay = %{
        "role" => "assistant",
        "tool_calls" => [
          %{
            "id" => "call_1",
            "function" => %{"name" => "read", "arguments" => Enum.join(@arguments)}
          }
        ]
      }

      assert %{"messages" => [%{"tool_calls" => [%{"function" => %{"arguments" => ^joined}}]}]} =
               Redactor.request(%{"messages" => [replay]}, @key)
    end

    test "choices and tool calls interleaved in one stream stay apart" do
      other = [~s({"query":), ~s("harbour"), "}", ""]

      events =
        for {a, b} <- Enum.zip(@arguments, other) do
          chunk([
            %{"index" => 1, "delta" => %{"content" => "one "}},
            %{
              "index" => 0,
              "delta" => %{
                "content" => "zero ",
                "tool_calls" => [
                  Map.put(arguments(b), "index", 1),
                  Map.put(arguments(a), "index", 0)
                ]
              }
            }
          ])
        end

      choices =
        events |> redacted() |> Enum.flat_map(& &1["choices"]) |> Enum.group_by(& &1["index"])

      join = fn index -> Enum.map_join(choices[index], & &1["delta"]["content"]) end

      assert join.(0) == Redactor.text(String.duplicate("zero ", 4), @key)
      assert join.(1) == Redactor.text(String.duplicate("one ", 4), @key)

      calls =
        choices[0]
        |> Enum.flat_map(& &1["delta"]["tool_calls"])
        |> Enum.group_by(& &1["index"], & &1["function"]["arguments"])

      assert %{"path" => _} = calls[0] |> Enum.join() |> Jason.decode!()
      assert %{"query" => _} = calls[1] |> Enum.join() |> Jason.decode!()
    end

    test "calls that share an index are told apart by their id" do
      whole = fn id, name, text ->
        chunk(call(0, %{"id" => id, "function" => %{"name" => name, "arguments" => text}}))
      end

      masked =
        [whole.("call_1", "read", ~s({"path":"a"})), whole.("call_2", "find", ~s({"query":"b"}))]
        |> redacted()
        |> pieces(call_arguments())

      assert [%{"path" => _}, %{"query" => _}] = Enum.map(masked, &Jason.decode!/1)
    end

    test "a call that goes on after another at the same index is still one call" do
      start = &call(0, %{"id" => &1, "function" => %{"name" => "read", "arguments" => &2}})
      more = &call(0, %{"id" => &1, "function" => %{"arguments" => &2}})

      [a, b, a_end, b_end] =
        [
          start.("call_1", ~s({"path":)),
          start.("call_2", ~s({"query":)),
          more.("call_1", ~s("a"})),
          more.("call_2", ~s("b"}))
        ]
        |> Enum.map(&chunk/1)
        |> redacted()
        |> pieces(call_arguments())

      assert %{"path" => _} = Jason.decode!(a <> a_end)
      assert %{"query" => _} = Jason.decode!(b <> b_end)
    end

    test "a custom tool's free-form input is joined per call" do
      input = &call(0, %{"id" => &1, "custom" => %{"name" => "patch", "input" => &2}})
      path = ["choices", Access.at(0), "delta", "tool_calls", Access.at(0), "custom", "input"]

      events = [input.("call_1", "again "), input.("call_1", "again "), input.("call_2", "other")]
      assert [a, b, other] = events |> Enum.map(&chunk/1) |> redacted() |> pieces(path)

      assert a <> b == Redactor.text("again again ", @key)
      assert other == Redactor.text("other", @key)
    end

    test "reasoning, refusals, legacy calls, legacy text and vendor fields are joined too" do
      for path <- [
            ["delta", "reasoning_content"],
            ["delta", "reasoning"],
            ["delta", "refusal"],
            ["delta", "audio", "transcript"],
            ["delta", "a_field_added_later"],
            ["text"]
          ] do
        keys = Enum.map(path, &Access.key(&1, %{}))
        choice = put_in(%{"index" => 0}, keys, "again ")
        masked = List.duplicate(chunk([choice]), 3) |> redacted()

        assert Enum.map_join(masked, &get_in(&1, ["choices", Access.at(0) | path])) ==
                 Redactor.text("again again again ", @key)
      end

      legacy = Enum.map(@arguments, &chunk(%{"function_call" => %{"arguments" => &1}}))
      path = ["choices", Access.at(0), "delta", "function_call", "arguments"]

      assert %{"path" => _} =
               legacy |> redacted() |> pieces(path) |> Enum.join() |> Jason.decode!()
    end

    test "protocol values and ids in a chunk stay what they were" do
      delta = %{"role" => "assistant", "content" => "hi"}
      choice = %{"index" => 0, "delta" => delta, "finish_reason" => "stop"}
      call = call(0, %{"id" => "call_1", "type" => "function", "function" => %{"name" => "read"}})

      assert [%{"object" => "chat.completion.chunk", "choices" => [masked]}, second] =
               redacted([chunk([choice]), chunk(call)])

      assert %{"index" => 0, "finish_reason" => "stop", "delta" => %{"role" => "assistant"}} =
               masked

      assert [%{"type" => "function", "id" => "call_" <> _, "function" => %{"name" => "read"}}] =
               get_in(second, ["choices", Access.at(0), "delta", "tool_calls"])
    end
  end

  describe "Responses" do
    test "the events that repeat the text match the joined deltas" do
      texts = List.duplicate("again ", 5)
      full = Enum.join(texts)
      part = %{"type" => "output_text", "text" => full}
      item = %{"type" => "message", "role" => "assistant", "content" => [part]}
      at = %{"output_index" => 0, "content_index" => 0}

      events =
        Enum.map(texts, &delta("response.output_text.delta", &1)) ++
          [
            event("response.output_text.done", Map.put(at, "text", full)),
            event("response.content_part.done", Map.put(at, "part", part)),
            event("response.output_item.done", %{"output_index" => 0, "item" => item}),
            event("response.completed", %{"response" => %{"output" => [item]}})
          ]

      {deltas, [done, part_done, item_done, completed]} = events |> redacted() |> Enum.split(5)
      masked = Enum.map(deltas, & &1["delta"])
      joined = Enum.join(masked)

      assert Enum.uniq(masked) == masked
      assert joined == Redactor.text(full, @key)
      assert done["text"] == joined
      assert part_done["part"]["text"] == joined
      assert get_in(item_done, ["item", "content", Access.at(0), "text"]) == joined

      assert get_in(completed, ["response", "output", Access.at(0), "content", Access.at(0)])[
               "text"
             ] ==
               joined
    end

    for {delta, done, item} <- [
          {"response.function_call_arguments.delta", "response.function_call_arguments.done",
           "function_call"},
          {"response.mcp_call_arguments.delta", "response.mcp_call_arguments.done", "mcp_call"}
        ] do
      test "#{delta} joins into the JSON the later events repeat" do
        full = Enum.join(@arguments)

        item = %{
          "type" => unquote(item),
          "call_id" => "call_1",
          "name" => "read",
          "arguments" => full
        }

        events =
          Enum.map(@arguments, &delta(unquote(delta), &1)) ++
            [
              event(unquote(done), %{"output_index" => 0, "arguments" => full}),
              event("response.output_item.done", %{"output_index" => 0, "item" => item}),
              event("response.completed", %{"response" => %{"output" => [item]}})
            ]

        {deltas, [done, item_done, completed]} = events |> redacted() |> Enum.split(4)
        joined = Enum.map_join(deltas, & &1["delta"])

        assert %{"path" => path, "depth" => _} = Jason.decode!(joined)
        refute path =~ "morgan"
        assert done["arguments"] == joined
        assert item_done["item"]["arguments"] == joined
        assert get_in(completed, ["response", "output", Access.at(0), "arguments"]) == joined

        # The client replays the item in its next request.
        assert %{"input" => [%{"arguments" => ^joined}]} =
                 Redactor.request(%{"input" => [item]}, @key)
      end
    end

    test "a code interpreter's program is masked whole, and its done event agrees" do
      # `code` is also where an error code sits, and those are kept.
      events = [
        delta("response.code_interpreter_call_code.delta", "4"),
        delta("response.code_interpreter_call_code.delta", "04"),
        event("response.code_interpreter_call_code.done", %{"output_index" => 0, "code" => "404"})
      ]

      assert [%{"delta" => a}, %{"delta" => b}, %{"code" => code}] = redacted(events)
      assert code == a <> b
      assert code == Redactor.text("404", @key)
    end

    test "free-form tool input, reasoning and refusals agree with what repeats them" do
      for {name, field} <- [
            {"response.custom_tool_call_input", "input"},
            {"response.reasoning_summary_text", "text"},
            {"response.reasoning_text", "text"},
            {"response.refusal", "refusal"}
          ] do
        deltas = List.duplicate(delta(name <> ".delta", "again "), 3)
        done = event(name <> ".done", %{"output_index" => 0, field => "again again again "})
        {deltas, [done]} = redacted(deltas ++ [done]) |> Enum.split(3)

        assert Enum.map_join(deltas, & &1["delta"]) == done[field], name
      end
    end

    test "items, parts and event types interleaved in one stream stay apart" do
      places = [
        {"response.output_text.delta", %{"output_index" => 0, "content_index" => 0}},
        {"response.output_text.delta", %{"output_index" => 0, "content_index" => 1}},
        {"response.output_text.delta", %{"output_index" => 1, "content_index" => 0}},
        {"response.reasoning_text.delta", %{"output_index" => 0, "content_index" => 0}},
        {"response.reasoning_summary_text.delta", %{"output_index" => 0, "summary_index" => 0}},
        {"response.reasoning_summary_text.delta", %{"output_index" => 0, "summary_index" => 1}}
      ]

      placed = Enum.with_index(places)

      events =
        for round <- 1..4, {{type, at}, index} <- placed do
          event(type, Map.merge(at, %{"delta" => "p#{index} ", "sequence_number" => round}))
        end

      by_place =
        events |> redacted() |> Enum.chunk_every(length(places)) |> Enum.zip_with(& &1)

      for {events, index} <- Enum.with_index(by_place) do
        assert Enum.map_join(events, & &1["delta"]) ==
                 Redactor.text(String.duplicate("p#{index} ", 4), @key)
      end
    end

    test "an item id that changes between events doesn't split a text" do
      events =
        for n <- 1..3,
            do: delta("response.output_text.delta", "again ", %{"item_id" => "msg_#{n}"})

      assert events |> redacted() |> Enum.map_join(& &1["delta"]) ==
               Redactor.text("again again again ", @key)
    end

    test "a delta sent as an object is joined per field" do
      type = "response.shell_call_output_content.delta"
      deltas = List.duplicate(delta(type, %{"stdout" => "out ", "stderr" => "err "}), 3)
      output = %{"stdout" => "out out out ", "stderr" => "err err err "}

      done =
        event("response.shell_call_output_content.done", %{
          "output_index" => 0,
          "output" => [output]
        })

      {deltas, [done]} = redacted(deltas ++ [done]) |> Enum.split(3)

      for field <- ["stdout", "stderr"] do
        assert Enum.map_join(deltas, & &1["delta"][field]) == hd(done["output"])[field]
      end
    end
  end

  describe "Gemini" do
    defp gemini(parts, fields \\ %{}) do
      candidate = Map.merge(%{"content" => %{"role" => "model", "parts" => parts}}, fields)
      %{"candidates" => [candidate], "modelVersion" => "gemini-3.1-pro"}
    end

    defp text(text), do: %{"text" => text}
    defp thought(text), do: %{"text" => text, "thought" => true}
    defp parts(events), do: Enum.flat_map(events, &hd(&1["candidates"])["content"]["parts"])

    test "equal texts get different filler, and join to the masked reply" do
      texts = List.duplicate("again ", 6)
      events = Enum.map(texts, &gemini([text(&1)]))
      masked = events |> redacted() |> parts() |> Enum.map(& &1["text"])

      assert Enum.map(masked, &byte_size/1) == Enum.map(texts, &byte_size/1)
      assert Enum.uniq(masked) == masked
      assert Enum.join(masked) == Redactor.text(Enum.join(texts), @key)

      # Without `alt=sse` the same stream is one JSON list.
      assert events |> Redactor.value(@key) |> parts() |> Enum.map(& &1["text"]) == masked
    end

    test "thoughts, answers, calls and candidates stay apart" do
      call = %{"functionCall" => %{"name" => "read", "args" => %{"path" => "again "}}}
      other = %{"index" => 1, "content" => %{"parts" => [text("again ")]}}

      events = [
        gemini([thought("again ")]),
        gemini([thought("again "), text("again ")]),
        # An index of 0 is left out, or not.
        gemini([text("again ")], %{"index" => 0}),
        Map.update!(gemini([text("again ")]), "candidates", &(&1 ++ [other])),
        %{"candidates" => [other]},
        gemini([call]),
        gemini([text("again ")], %{"finishReason" => "STOP"})
      ]

      masked = redacted(events)
      whole = &Redactor.text(String.duplicate("again ", &1), @key)
      join = &Enum.map_join(&1, fn part -> part["text"] end)
      own = masked |> List.delete_at(4) |> parts()

      assert own |> Enum.take(2) |> join.() == whole.(2)
      assert own |> Enum.slice(2, 3) |> join.() == whole.(3)
      assert Enum.at(own, 5) == Redactor.value(call, @key)
      assert List.last(own)["text"] == whole.(1)

      [_own, %{"content" => first}] = Enum.at(masked, 3)["candidates"]
      [%{"content" => second}] = Enum.at(masked, 4)["candidates"]
      assert join.(first["parts"] ++ second["parts"]) == whole.(2)
    end

    test "log probabilities are left out, and a tool's own field of that name stays" do
      call = %{"functionCall" => %{"name" => "score", "args" => %{"logprobs" => [1]}}}
      result = %{"chosenCandidates" => [%{"token" => "again", "logProbability" => -0.5}]}
      event = gemini([call], %{"logprobsResult" => result, "avgLogprobs" => -0.5})

      for masked <- [hd(redacted([event])), Redactor.value(event, @key)] do
        assert %{"candidates" => [%{"logprobsResult" => nil} = candidate]} = masked

        assert [%{"functionCall" => %{"args" => %{"logprobs" => [_]}}}] =
                 candidate["content"]["parts"]
      end
    end
  end

  test "log probabilities and token ids are left out of a reply that wasn't streamed" do
    entry = %{"token" => "again", "bytes" => [97], "logprob" => -0.5, "top_logprobs" => []}
    message = %{"role" => "assistant", "content" => "again again"}
    choice = %{"index" => 0, "message" => message, "logprobs" => %{"content" => [entry, entry]}}
    reply = %{"object" => "chat.completion", "choices" => [Map.put(choice, "token_ids", [9906])]}

    part = %{"type" => "output_text", "text" => "again", "logprobs" => [entry]}
    item = %{"type" => "message", "role" => "assistant", "content" => [part]}
    response = %{"object" => "response", "top_logprobs" => 2, "output" => [item]}

    legacy = %{"choices" => [%{"text" => "again", "logprobs" => %{"tokens" => ["again"]}}]}

    assert %{"choices" => [%{"logprobs" => nil, "token_ids" => []} = masked]} =
             Redactor.value(reply, @key)

    assert masked["message"]["content"] == Redactor.text("again again", @key)

    assert %{"top_logprobs" => 2, "output" => [%{"content" => [%{"logprobs" => []}]}]} =
             Redactor.value(response, @key)

    assert [%{"choices" => [%{"logprobs" => nil}]}] = Redactor.value([legacy], @key)
  end

  test "log probabilities and token ids are left out of a stream, which they spell piece by piece" do
    logprobs = %{"content" => [%{"token" => "again", "bytes" => [97], "logprob" => -0.5}]}
    choice = %{"index" => 0, "delta" => %{"content" => "again"}, "token_ids" => [9906]}

    part = %{"type" => "output_text", "text" => "again", "logprobs" => logprobs["content"]}

    events = [
      chunk([Map.put(choice, "logprobs", logprobs)]),
      delta("response.output_text.delta", "again", %{"logprobs" => logprobs["content"]}),
      event("response.content_part.done", %{"output_index" => 0, "part" => part}),
      event("response.created", %{"response" => %{"top_logprobs" => 2}})
    ]

    assert [%{"choices" => [choice]}, delta, done, created] = redacted(events)
    assert %{"logprobs" => nil, "token_ids" => []} = choice
    assert delta["logprobs"] == []
    assert done["part"]["logprobs"] == []
    assert created["response"]["top_logprobs"] == 2
  end

  test "every spelling of log probabilities and token ids is left out, where providers put them" do
    for name <- ~w(logprobs top_logprobs prompt_logprobs output_token_logprobs token_ids
                   prompt_token_ids output_token_ids completion_token_ids) do
      fields = %{name => [9906, 9906, "again"]}
      choice = Map.merge(%{"index" => 0, "delta" => fields, "message" => fields}, fields)
      event = Map.merge(chunk([Map.put(choice, "meta_info", fields)]), fields)

      assert [%{^name => [], "choices" => [masked]}] = redacted([event])

      assert %{
               ^name => [],
               "delta" => %{^name => []},
               "message" => %{^name => []},
               "meta_info" => %{^name => []}
             } = masked
    end
  end

  test "they are left out of a message that sends a call id as null" do
    entry = %{"token" => "again", "bytes" => [97], "logprob" => -0.5}
    part = %{"type" => "output_text", "text" => "again", "logprobs" => [entry, entry]}

    for id <- ~w(tool_use_id tool_call_id call_id) do
      message = %{"role" => "assistant", "content" => [part], id => nil}
      item = Map.put(message, "type", "message")

      events = [
        event("response.completed", %{"response" => %{"output" => [item]}}),
        chunk([%{"index" => 0, "message" => message}])
      ]

      assert [%{"response" => %{"output" => [item]}}, %{"choices" => [%{"message" => message}]}] =
               redacted(events)

      assert %{"content" => [%{"logprobs" => []}]} = item
      assert %{"content" => [%{"logprobs" => []}]} = message
    end
  end

  test "a caller's own field of such a name stays, in tools, schemas and tool input" do
    schema = %{
      "type" => "object",
      "properties" => %{
        "logprobs" => %{"type" => "boolean"},
        "token_ids" => %{"type" => "array", "items" => %{"type" => "integer"}}
      }
    }

    tool = %{"type" => "function", "name" => "score", "parameters" => schema}
    format = %{"format" => %{"type" => "json_schema", "name" => "answer", "schema" => schema}}
    settings = %{"tools" => [tool], "text" => format}
    input = %{"logprobs" => [1], "token_ids" => %{"a" => 1}}

    call = %{"type" => "tool_use", "id" => "toolu_1", "name" => "score", "input" => input}
    result = %{"type" => "mcp_tool_result", "content" => [Map.put(input, "type", "text")]}
    created = event("response.created", %{"response" => settings})
    start = &event("content_block_start", %{"index" => 0, "content_block" => &1})
    message = chunk(%{"tool_calls" => [%{"function" => %{"arguments" => input}}]})

    assert [created, call_start, result_start, message] =
             redacted([created, start.(call), start.(result), message])

    request = Redactor.request(settings, @key)
    assert created["response"] == request
    assert get_in(request, ["tools", Access.at(0), "parameters"]) == schema

    masked = Redactor.value(input, @key)
    assert %{"logprobs" => [_], "token_ids" => %{"a" => _}} = masked
    assert call_start["content_block"] == Redactor.value(call, @key)
    assert call_start["content_block"]["input"] == masked
    assert result_start["content_block"] == Redactor.value(result, @key)

    assert masked ==
             get_in(message, ["choices", Access.at(0), "delta", "tool_calls", Access.at(0)])
             |> get_in(["function", "arguments"])
  end

  describe "streams that aren't well formed" do
    @marker "morgan"

    defp marked do
      item = %{"type" => "function_call", "name" => "read", "arguments" => ~s({"q":"#{@marker}"})}

      [
        chunk(%{"role" => "assistant", "content" => "#{@marker} "}),
        chunk(%{"content" => "#{@marker} "}),
        chunk(
          call(0, %{"id" => "call_1", "function" => %{"name" => "read", "arguments" => ~s({"q)}})
        ),
        chunk(call(0, arguments(~s(":"#{@marker}"})))),
        delta("response.output_text.delta", "#{@marker} "),
        delta("response.function_call_arguments.delta", ~s({"q":)),
        delta("response.function_call_arguments.delta", ~s("#{@marker}"})),
        event("response.output_item.done", %{"output_index" => 0, "item" => item}),
        event("content_block_delta", %{"index" => 0, "delta" => %{"text" => @marker}}),
        event("content_block_delta", %{"index" => 1, "delta" => %{"partial_json" => ~s({"q":)}}),
        event("content_block_delta", %{
          "index" => 1,
          "delta" => %{"partial_json" => ~s("#{@marker}"})}
        }),
        gemini([thought("#{@marker} "), text("#{@marker} ")]),
        gemini([text("#{@marker} "), %{"functionCall" => %{"args" => %{"q" => @marker}}}])
      ]
    end

    test "a stream cut anywhere shows nothing" do
      body = stream(marked())

      for size <- 1..byte_size(body) do
        masked = body |> binary_part(0, size) |> Redactor.sse(@key)
        refute masked =~ @marker, "cut at #{size}"
      end
    end

    test "arguments that never became JSON are masked as text and keep their sizes" do
      cut = Enum.take(@arguments, 2)
      masked = cut |> Enum.map(&delta("response.function_call_arguments.delta", &1)) |> redacted()

      assert Enum.map(masked, &byte_size(&1["delta"])) == Enum.map(cut, &byte_size/1)
      assert Enum.map_join(masked, & &1["delta"]) == cut |> Enum.join() |> Redactor.text(@key)
    end

    test "events of any shape are masked" do
      shapes = [
        chunk([@marker, nil, 5, [@marker], %{"delta" => @marker}, %{"index" => @marker}]),
        chunk([%{"index" => %{"a" => @marker}, "delta" => %{"content" => [@marker]}}]),
        chunk(%{"tool_calls" => @marker}),
        chunk(%{"tool_calls" => %{"function" => %{"arguments" => @marker}}}),
        chunk(%{"tool_calls" => [@marker, %{"id" => 5, "function" => @marker}]}),
        chunk(%{"tool_calls" => [%{"function" => %{"arguments" => %{"q" => @marker}}}]}),
        chunk(%{"content" => %{"text" => @marker}}),
        %{"choices" => @marker},
        %{"choices" => %{"delta" => %{"content" => @marker}}},
        %{"candidates" => @marker},
        %{"candidates" => %{"content" => @marker}},
        %{"candidates" => [@marker, %{"content" => @marker}, [@marker]]},
        %{"candidates" => [%{"index" => @marker, "content" => %{"parts" => @marker}}]},
        gemini([
          @marker,
          nil,
          %{"text" => [@marker]},
          %{"text" => @marker, "thought" => @marker}
        ]),
        %{"delta" => @marker},
        event("response.output_text.delta", %{"delta" => [@marker, %{"text" => @marker}]}),
        event("response.output_text.delta", %{"output_index" => @marker, "delta" => @marker}),
        event("response.function_call_arguments.delta", %{"delta" => %{"q" => @marker}}),
        event("a_type_added_later", %{"delta" => @marker}),
        event("content_block_delta", %{"delta" => @marker}),
        event("content_block_delta", %{"index" => 0, "delta" => %{"text" => %{"a" => @marker}}}),
        Jason.encode!([chunk(%{"content" => @marker}), @marker]),
        Jason.encode!(@marker),
        ~s({"choices":[{"delta":{"content":"#{@marker}),
        @marker
      ]

      for shape <- shapes do
        refute redact([shape]) =~ @marker, inspect(shape)
        refute inspect(Redactor.value([gemini([]), shape], @key)) =~ @marker, inspect(shape)
      end

      masked = redact(shapes)
      refute masked =~ @marker
      assert length(SSE.parse_json(masked)) == length(shapes)
    end

    test "chunks sent as a JSON list are joined with the others" do
      events = [chunk(%{"content" => "again "}), Jason.encode!([chunk(%{"content" => "again "})])]
      [%{json: first}, %{data: second}] = events |> redact() |> SSE.parse_json()

      assert get_in(first, content()) <> get_in(hd(Jason.decode!(second)), content()) ==
               Redactor.text("again again ", @key)
    end
  end

  describe "arguments from a damaged stream" do
    # With pieces missing or out of order, what is left can still be JSON, in
    # which a value stands where a field name was. Field names are kept.
    @pieces [~s({"), ~s(a":"), "Morgan", ~s(","b), ~s(":"), ~s(x"})]

    defp chat_piece(text), do: chunk(call(0, arguments(text)))

    defp block_piece(text),
      do: event("content_block_delta", %{"index" => 0, "delta" => %{"partial_json" => text}})

    defp responses_piece({text, number}) do
      delta("response.function_call_arguments.delta", text, %{"sequence_number" => number})
    end

    test "a frame that isn't JSON turns every streamed argument into text" do
      for piece <- [
            &chat_piece/1,
            &block_piece/1,
            &delta("response.mcp_call_arguments.delta", &1)
          ] do
        [a, b, c, d, e, f] = Enum.map(@pieces, piece)
        broken = &binary_part(Jason.encode!(&1), 0, 30)

        refute redact([a, broken.(b), c, broken.(d), e, f]) =~ "Morgan"
        # Wherever it is, and whatever it was.
        whole = piece.(~s({"Morgan":1}))
        for events <- [[whole, "{"], ["", whole]], do: refute(redact(events) =~ "Morgan")
        assert redact([whole, "[DONE]"]) =~ "Morgan"
      end
    end

    test "so does an argument piece that isn't a string, but null is no piece" do
      for piece <- [
            &chat_piece/1,
            &block_piece/1,
            &delta("response.mcp_call_arguments.delta", &1)
          ] do
        [a, _b, c, _d, e, f] = Enum.map(@pieces, piece)

        for odd <- [7, true, ["x"], %{"q" => "x"}],
            do: refute(redact([a, piece.(odd), c, piece.(odd), e, f]) =~ "Morgan", inspect(odd))

        assert redact([piece.(nil), piece.(~s({"Morgan":1}))]) =~ "Morgan"
      end
    end

    test "so does an event that is JSON but no object or list" do
      for piece <- [
            &chat_piece/1,
            &block_piece/1,
            &delta("response.mcp_call_arguments.delta", &1)
          ] do
        [a, _b, c, _d, e, f] = Enum.map(@pieces, piece)

        for odd <- ["null", "5", ~s("x"), "[null]"],
            do: refute(redact([a, odd, c, odd, e, f]) =~ "Morgan", odd)
      end
    end

    test "so does a list of choices or calls, or a function, of another kind" do
      [a, b, c, d, e, f] = @pieces

      for odd <- [
            &chunk(%{"tool_calls" => arguments(&1)}),
            &chunk(%{"tool_calls" => &1}),
            &chunk(call(0, %{"function" => &1})),
            &chunk(call(0, %{"function" => [&1]})),
            &chunk(%{"tool_calls" => [&1]}),
            &chunk(%{"function_call" => &1}),
            &%{"choices" => %{"index" => 0, "delta" => call(0, arguments(&1))}}
          ] do
        events = [chat_piece(a), odd.(b), chat_piece(c), odd.(d), chat_piece(e), chat_piece(f)]
        refute redact(events) =~ "Morgan", inspect(odd.(b))
      end

      absent = [chunk(%{"tool_calls" => nil, "function_call" => nil}), %{"choices" => nil}]
      assert redact([chat_piece(~s({"Morgan":1})) | absent]) =~ "Morgan"
    end

    test "so do pieces that went astray, which join into no JSON of their own" do
      at = fn text, index, choice ->
        chunk([%{"index" => choice, "delta" => call(index, arguments(text))}])
      end

      item = &Map.put(responses_piece({&1, &2}), "output_index", &3)
      block = &Map.put(block_piece(&1), "index", &2)

      for {piece, astray} <- [
            {fn text, _n -> at.(text, 0, 0) end, fn text, _n -> at.(text, "0", 0) end},
            {fn text, _n -> at.(text, 0, 0) end, fn text, _n -> at.(text, 1, 0) end},
            {fn text, _n -> at.(text, 0, 0) end, fn text, _n -> at.(text, 0, "0") end},
            {&item.(&1, &2, 0), &item.(&1, &2, "0")},
            {fn text, _n -> block.(text, 0) end, fn text, _n -> block.(text, "0") end}
          ] do
        events =
          for {text, n} <- Enum.with_index(@pieces),
              do: if(n in [1, 3], do: astray.(text, n), else: piece.(text, n))

        refute redact(events) =~ "Morgan", inspect(hd(events))
      end
    end

    test "a call cut short turns the other calls into text, and an empty one doesn't" do
      whole = chunk(call(0, arguments(~s({"Morgan":1}))))

      refute redact([whole, chunk(call(1, arguments(~s({"a":))))]) =~ "Morgan"
      refute redact([whole, chunk(call(1, arguments("5")))]) =~ "Morgan"
      assert redact([whole, chunk(call(1, arguments("")))]) =~ "Morgan"
    end

    test "so does a sequence number that skips, repeats or goes back" do
      swapped = [{"{", 1}, {~s("Morgan"), 4}, {":", 3}, {~s("name"), 2}, {"}", 5}]
      missing = [{~s({"), 1}, {"Morgan", 3}, {~s(":"), 5}, {~s(x"}), 6}]
      repeated = [{~s({"Morgan":1), 1}, {"}", 1}]
      unreadable = [{~s({"Morgan":1), 1}, {"}", "2"}]

      for pieces <- [swapped, missing, repeated, unreadable],
          do: refute(pieces |> Enum.map(&responses_piece/1) |> redact() =~ "Morgan")

      # An event without a number, such as a proxy's own, says nothing.
      in_order = Enum.map([{~s({"Morgan":), 4}, {"1}", 5}], &responses_piece/1)
      assert in_order |> Enum.intersperse(%{"type" => "ping"}) |> redact() =~ "Morgan"
    end

    test "it is reported, and a whole stream or one without arguments isn't" do
      unreadable? = &(&1 |> stream() |> Redactor.unreadable_arguments?())
      whole = chat_piece(~s({"Morgan":1}))

      assert unreadable?.([chat_piece(~s({"Morgan":))])
      assert unreadable?.([whole, "{"])
      refute unreadable?.([whole, "[DONE]"])
      refute unreadable?.([chat_piece(""), "{"])
      refute unreadable?.([chunk(%{"content" => "again "}), "{"])
    end

    test "the text of a damaged stream is still joined" do
      events = [chunk(%{"content" => "again "}), "{", chunk(%{"content" => "again "})]
      [first, nil, last] = redacted(events)

      assert get_in(first, content()) <> get_in(last, content()) ==
               Redactor.text("again again ", @key)
    end
  end

  describe "the work a stream takes" do
    # Counted in reductions, so the result doesn't depend on the machine's speed.
    defp reductions(body) do
      Task.await(
        Task.async(fn ->
          {:reductions, before} = Process.info(self(), :reductions)
          Redactor.sse(body, @key)
          {:reductions, later} = Process.info(self(), :reductions)
          later - before
        end),
        60_000
      )
    end

    for {name, build} <- [
          {"one long text", quote(do: fn _n -> chunk(%{"content" => "again "}) end)},
          {"one long argument string",
           quote(
             do: fn n ->
               chunk(call(0, arguments(if(n == 1, do: ~s({"a":"x), else: "again "))))
             end
           )},
          {"one long Gemini text", quote(do: fn _n -> gemini([text("again ")]) end)},
          {"many interleaved items",
           quote(
             do: fn n ->
               delta("response.output_text.delta", "again ", %{"output_index" => rem(n, 997)})
             end
           )},
          {"a call id on every chunk",
           quote(
             do: fn n ->
               chunk(
                 call(0, %{
                   "id" => "call_#{n}",
                   "function" => %{"name" => "a", "arguments" => "{}"}
                 })
               )
             end
           )}
        ] do
      test "grows with its size: #{name}" do
        build = unquote(build)
        [small, large] = for count <- [1_000, 4_000], do: 1..count |> Enum.map(build) |> stream()
        assert reductions(large) < 6 * reductions(small)
      end
    end

    test "grows with its size: fields nested in one delta" do
      nested = fn depth ->
        Enum.reduce(1..depth, "x", fn _level, inner -> %{"text" => "again", "more" => inner} end)
      end

      [small, large] = for depth <- [1_000, 4_000], do: stream([chunk(nested.(depth))])
      assert reductions(large) < 6 * reductions(small)
    end
  end
end
