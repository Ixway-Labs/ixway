defmodule Ixway.Shape.SplicerTest do
  # Pure functions over binaries; the corpus is read-only.
  use ExUnit.Case, async: true

  alias Ixway.Observe.{Block, Blocks}
  alias Ixway.SessionFixture
  alias Ixway.Shape.Splicer

  defp addresses(spans), do: MapSet.new(spans, &{&1.message_index, &1.block_index})

  # The observation plane's addresses for the same body: every tool_result
  # block under `messages` that carries a content value. `canonicalize/1`
  # drops nil members, so a `content: null` block has no "content" key here,
  # matching the scanner's "nothing to replace".
  defp walked_addresses(decoded) do
    for %Block{section: :messages, block_type: "tool_result", canonical: canonical} = block <-
          Blocks.walk(decoded),
        Map.has_key?(canonical, "content"),
        into: MapSet.new() do
      {block.message_index, block.block_index}
    end
  end

  defp content_at(decoded, %{message_index: mi, block_index: bi}) do
    decoded["messages"]
    |> Enum.at(mi)
    |> Map.fetch!("content")
    |> Enum.at(bi)
    |> Map.fetch!("content")
  end

  describe "scan/1 on hand-built bodies" do
    test "long plain, UTF-8 and escaped runs keep exact offsets and surrounding wire bytes" do
      prefix =
        ~s({ "opaque": "kept\\u0041", "messages": [{"content": [{"type":"tool_result", "content": )

      suffix = ~s(, "signature":"untouched"}]}], "extension": [1, 2] })

      for text <- [
            String.duplicate("plain output line ", 20_000),
            String.duplicate("λ🦊[]{}", 20_000),
            String.duplicate("\\\"quoted\\\"\\n", 10_000)
          ] do
        encoded = Jason.encode!(text)
        body = prefix <> encoded <> suffix
        assert {:ok, [span]} = Splicer.scan(body)
        assert span.start == byte_size(prefix)
        assert span.len == byte_size(encoded)
        assert Splicer.slice(body, span) == encoded

        assert Splicer.splice(body, [{span, ~s("replacement")}]) ==
                 prefix <> ~s("replacement") <> suffix
      end
    end

    test "quotes and escapes at every run alignment keep the complete string span" do
      for offset <- 0..15, tail <- 0..9 do
        text = String.duplicate("x", offset) <> "\\\"λ" <> String.duplicate("y", tail)
        encoded = Jason.encode!(text)
        prefix = ~s({"messages":[{"content":[{"type":"tool_result","content":)
        suffix = ~s(,"signature":"kept"}]}]})
        body = prefix <> encoded <> suffix
        assert {:ok, [span]} = Splicer.scan(body)
        assert Splicer.slice(body, span) == encoded
        assert Splicer.splice(body, [{span, ~s("folded")}]) == prefix <> ~s("folded") <> suffix
      end
    end

    test "an unterminated long run or final escape fails closed" do
      prefix = ~s({"messages":[{"content":[{"type":"tool_result","content":")
      run = String.duplicate("long result ", 20_000)

      for ending <- ["", "\\", "\\\""] do
        assert Splicer.scan(prefix <> run <> ending) == :error
      end
    end

    test "addresses string-form and array-form content by (message_index, block_index)" do
      body = ~s({"model":"m","messages":[
        {"role":"user","content":"hi"},
        {"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"x","input":{}}]},
        {"role":"user","content":[
          {"type":"tool_result","tool_use_id":"t1","content":"plain \\"quoted\\" with } and ] inside"},
          {"type":"text","text":"not a tool result"},
          {"type":"tool_result","tool_use_id":"t2","is_error":true,"content":[{"type":"text","text":"a]b}c"},{"type":"image","source":{"type":"base64","data":"AA=="}}]}
        ]}
      ]})

      assert {:ok, [first, second]} = Splicer.scan(body)

      assert %{message_index: 2, block_index: 0, kind: :string} = first
      assert Splicer.slice(body, first) == ~s("plain \\"quoted\\" with } and ] inside")

      assert %{message_index: 2, block_index: 2, kind: :array} = second

      assert Splicer.slice(body, second) ==
               ~s([{"type":"text","text":"a]b}c"},{"type":"image","source":{"type":"base64","data":"AA=="}}])

      # The span is the value and nothing else: decoding it alone gives the
      # same value the decoder finds at that address.
      decoded = Jason.decode!(body)
      assert Jason.decode!(Splicer.slice(body, first)) == content_at(decoded, first)
      assert Jason.decode!(Splicer.slice(body, second)) == content_at(decoded, second)
    end

    test "the type key may come after the content key, and other members are irrelevant" do
      body =
        ~s({"messages":[{"content":[{"tool_use_id":"t","content":"late","cache_control":{"type":"ephemeral"},"type":"tool_result"}],"role":"user"}]})

      assert {:ok, [%{message_index: 0, block_index: 0, kind: :string} = span]} =
               Splicer.scan(body)

      assert Splicer.slice(body, span) == ~s("late")
    end

    test "a block whose content is null, absent, or an object yields no span" do
      body = ~s({"messages":[{"role":"user","content":[
        {"type":"tool_result","tool_use_id":"a","content":null},
        {"type":"tool_result","tool_use_id":"b"},
        {"type":"tool_result","tool_use_id":"c","content":{"odd":true}},
        {"type":"tool_result","tool_use_id":"d","content":"yes"}
      ]}]})

      assert {:ok, [%{block_index: 3}]} = Splicer.scan(body)
    end

    test "bare-string message content, role system inside messages, and unknown block types are walked, not rejected" do
      body = ~s({"messages":[
        {"role":"system","content":"you are"},
        {"role":"user","content":"plain"},
        {"role":"user","content":[{"type":"mystery","content":"no"},{"type":"tool_result","tool_use_id":"t","content":"yes"}]},
        "not even an object",
        {"role":"user","content":[{"type":"tool_result","tool_use_id":"u","content":[]}]}
      ]})

      assert {:ok, spans} = Splicer.scan(body)
      assert addresses(spans) == MapSet.new([{2, 1}, {4, 0}])
      assert Enum.map(spans, & &1.kind) == [:string, :array]
    end

    test "duplicate keys follow the decoder — on this runtime the first one wins" do
      # Jason 1.4.5 over OTP's `:json` keeps the first occurrence of a
      # repeated key. The decoder is the authority, so the agreement
      # assertion is the one that matters; the literal one documents what
      # that currently means and will fail loudly if the decoder changes.
      body = ~s({
        "messages":[
          {"role":"user","content":[{"type":"tool_result","tool_use_id":"y","content":"kept"}],
                         "content":[{"type":"text","text":"t"},{"type":"tool_result","tool_use_id":"z","content":"dropped"}]},
          {"role":"user","content":[{"type":"tool_result","type":"text","content":"is a result"}]},
          {"role":"user","content":[{"type":"text","type":"tool_result","content":"not a result"}]},
          {"role":"user","content":[{"type":"tool_result","content":"first","content":"second"}]},
          {"role":"user","content":[{"type":"tool_result","content":null,"content":"not replaceable"}]}
        ],
        "messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"also dropped"}]}]
      })

      assert {:ok, spans} = Splicer.scan(body)
      assert addresses(spans) == walked_addresses(Jason.decode!(body))

      assert Enum.map(spans, &{&1.message_index, &1.block_index, Splicer.slice(body, &1)}) ==
               [{0, 0, ~s("kept")}, {1, 0, ~s("is a result")}, {3, 0, ~s("first")}]
    end

    test "whitespace anywhere the grammar allows it" do
      body =
        ~s(  {\n "messages" :\t[ { "role" : "user" ,\n "content" : [ { "type" : "tool_result" , "tool_use_id" : "t" , "content" : "v" } ] } ]\n}\n)

      assert {:ok, [span]} = Splicer.scan(body)
      assert Splicer.slice(body, span) == ~s("v")
    end

    test "escapes inside strings do not end them early" do
      body =
        ~s({"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"\\"}]","content":"\\\\\\"}\\u0022]"}]}]})

      assert {:ok, [span]} = Splicer.scan(body)
      assert Splicer.slice(body, span) == ~s("\\\\\\"}\\u0022]")
      assert Jason.decode!(Splicer.slice(body, span)) == "\\\"}\"]"
    end

    test "a body with no messages, or messages that is not an array, has no spans" do
      assert {:ok, []} = Splicer.scan(~s({"model":"m"}))
      assert {:ok, []} = Splicer.scan(~s({"messages":"nope"}))
      assert {:ok, []} = Splicer.scan(~s({"messages":[]}))
      assert {:ok, []} = Splicer.scan(~s({}))
    end

    test "anything the scanner cannot walk to the end is :error, never a raise" do
      for body <- [
            "",
            "[]",
            "null",
            ~s({"messages":[{"role":"user","content":[{"type":"tool_result","content":"unterminated),
            ~s({"messages":[{"role":"user","content":[{"type":"tool_result","content":"x"}]}]),
            ~s({"messages":[{"role":"user" "content":[]}]}),
            ~s({"messages":[{"role":"user","content":[]}]} trailing),
            ~s({"messages":[{"role":"user","content":[{"type":"tool_result","content":"x"}]}]}}),
            ~s({"a":1,})
          ] do
        assert Splicer.scan(body) == :error, "expected :error for #{inspect(body)}"
      end
    end
  end

  describe "splice/2" do
    test "replaces exactly the spans and keeps every other byte" do
      body =
        ~s({"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"one"},{"type":"tool_result","tool_use_id":"b","content":["two"]}]}],"tail":1})

      {:ok, [a, b]} = Splicer.scan(body)

      spliced = Splicer.splice(body, [{b, "[]"}, {a, ~s("1")}])

      assert spliced ==
               ~s({"messages":[{"role":"user","content":[{"type":"tool_result","tool_use_id":"a","content":"1"},{"type":"tool_result","tool_use_id":"b","content":[]}]}],"tail":1})

      assert Splicer.splice(body, []) == body

      assert Splicer.splice(body, [{a, Splicer.slice(body, a)}, {b, Splicer.slice(body, b)}]) ==
               body
    end

    test "overlapping spans are a programming error" do
      body = ~s({"messages":[]})
      span = %{message_index: 0, block_index: 0, kind: :string, start: 2, len: 5}
      overlap = %{span | start: 4}

      assert_raise ArgumentError, ~r/overlapping/, fn ->
        Splicer.splice(body, [{span, "x"}, {overlap, "y"}])
      end
    end
  end

  describe "over the fixture corpus" do
    # Every recorded request of every session, as the client's raw bytes.
    defp corpus do
      for name <- SessionFixture.names(), {seq, raw} <- SessionFixture.raw_requests(name) do
        {"#{name}/#{seq}", raw}
      end
    end

    test "every span decodes to the value the decoder finds at its address" do
      bodies = corpus()
      assert bodies != []

      spans_seen =
        for {label, raw} <- bodies, reduce: 0 do
          count ->
            assert {:ok, spans} = Splicer.scan(raw), "#{label} did not scan"
            decoded = Jason.decode!(raw)

            for span <- spans do
              assert Jason.decode!(Splicer.slice(raw, span)) == content_at(decoded, span),
                     "#{label}: span #{inspect(span)} does not cover the content value"

              assert span.kind ==
                       if(is_binary(content_at(decoded, span)), do: :string, else: :array)
            end

            count + length(spans)
        end

      # The corpus has to exercise both forms for the assertion above to mean
      # anything; the README documents both shapes as present.
      assert spans_seen > 50
    end

    test "addressing agrees with Observe.Blocks.walk/1 on every body, odd shapes included" do
      for {label, raw} <- corpus() do
        {:ok, spans} = Splicer.scan(raw)
        assert addresses(spans) == walked_addresses(Jason.decode!(raw)), "#{label}"
      end
    end

    test "byte fidelity outside a spliced range: every byte the client sent outside a span reaches the output unchanged, in order" do
      # Headroom's `byte_fidelity_outside_compressed_block`, on our corpus.
      # Every span is replaced with a value of a different length, then the
      # original's inter-span segments are located in the output by walking
      # both with a running offset — not by re-running the splice.
      for {label, raw} <- corpus() do
        {:ok, spans} = Splicer.scan(raw)

        replacements =
          for span <- spans do
            {span,
             if(span.kind == :string,
               do: ~s("shaped"),
               else: ~s([{"type":"text","text":"shaped"}])
             )}
          end

        spliced = Splicer.splice(raw, replacements)

        {cursor, offset} =
          Enum.reduce(replacements, {0, 0}, fn {%{start: start, len: len}, replacement},
                                               {cursor, offset} ->
            segment = binary_part(raw, cursor, start - cursor)

            assert binary_part(spliced, cursor + offset, byte_size(segment)) == segment,
                   "#{label}: bytes #{cursor}..#{start} changed"

            {start + len, offset + byte_size(replacement) - len}
          end)

        tail = binary_part(raw, cursor, byte_size(raw) - cursor)

        assert binary_part(spliced, cursor + offset, byte_size(tail)) == tail,
               "#{label}: tail changed"

        assert byte_size(spliced) == byte_size(raw) + offset

        # And the result is still the same request everywhere else.
        decoded = Jason.decode!(raw)
        shaped = Jason.decode!(spliced)
        assert Map.delete(shaped, "messages") == Map.delete(decoded, "messages")
        assert addresses(elem(Splicer.scan(spliced), 1)) == addresses(spans)
      end
    end

    test "replacing every span with its own bytes is the identity" do
      for {label, raw} <- corpus() do
        {:ok, spans} = Splicer.scan(raw)
        assert Splicer.splice(raw, Enum.map(spans, &{&1, Splicer.slice(raw, &1)})) == raw, label
      end
    end
  end

  describe "generated bodies" do
    # No StreamData in this project (and no new dependency for one test
    # file): a small seeded generator of bodies with hostile content —
    # quotes, backslashes, braces and brackets inside strings, nested
    # arrays, keys in random order, random whitespace.
    @alphabet ~c(ab{}[]":,\\ \n) ++ [?é]

    defp gen_string(state) do
      {len, state} = rand(state, 12)
      {chars, state} = Enum.map_reduce(1..len//1, state, fn _i, s -> rand_elem(s, @alphabet) end)
      {List.to_string(chars), state}
    end

    defp rand(state, bound) do
      {value, state} = :rand.uniform_s(bound, state)
      {value - 1, state}
    end

    defp rand_elem(state, list) do
      {index, state} = rand(state, length(list))
      {Enum.at(list, index), state}
    end

    defp gen_block(state) do
      {shape, state} = rand(state, 5)
      {text, state} = gen_string(state)

      block =
        case shape do
          0 ->
            %{"type" => "text", "text" => text}

          1 ->
            %{"type" => "tool_result", "tool_use_id" => text, "content" => text}

          2 ->
            %{
              "type" => "tool_result",
              "tool_use_id" => "t",
              "content" => [
                %{"type" => "text", "text" => text},
                %{"type" => "text", "text" => "x"}
              ]
            }

          3 ->
            %{"type" => "tool_result", "tool_use_id" => "t", "content" => nil}

          4 ->
            %{
              "type" => "tool_use",
              "id" => "i",
              "name" => text,
              "input" => %{"k" => [text, %{"n" => 1}]}
            }
        end

      {block, state}
    end

    defp gen_message(state) do
      {kind, state} = rand(state, 3)

      case kind do
        0 ->
          {text, state} = gen_string(state)
          {%{"role" => "user", "content" => text}, state}

        _list ->
          {count, state} = rand(state, 4)
          {blocks, state} = Enum.map_reduce(1..count//1, state, fn _i, s -> gen_block(s) end)
          {%{"role" => "user", "content" => blocks}, state}
      end
    end

    defp gen_body(seed) do
      state = :rand.seed_s(:exsss, {seed, 7, 11})
      {count, state} = rand(state, 6)
      {messages, state} = Enum.map_reduce(1..count//1, state, fn _i, s -> gen_message(s) end)
      {pretty?, _state} = rand(state, 2)

      body = %{
        "model" => "m",
        "messages" => messages,
        "metadata" => %{"content" => "decoy", "messages" => []}
      }

      Jason.encode!(body, pretty: pretty? == 1)
    end

    test "scan agrees with the decoder and splice keeps fidelity on 300 generated bodies" do
      for seed <- 1..300 do
        raw = gen_body(seed)
        decoded = Jason.decode!(raw)

        assert {:ok, spans} = Splicer.scan(raw), "seed #{seed}"
        assert addresses(spans) == walked_addresses(decoded), "seed #{seed}"

        for span <- spans do
          assert Jason.decode!(Splicer.slice(raw, span)) == content_at(decoded, span),
                 "seed #{seed}"
        end

        spliced = Splicer.splice(raw, Enum.map(spans, &{&1, ~s("s")}))
        shaped = Jason.decode!(spliced)

        assert Map.delete(shaped, "messages") == Map.delete(decoded, "messages"), "seed #{seed}"

        for span <- spans do
          assert content_at(shaped, span) == "s", "seed #{seed}"
        end
      end
    end
  end
end
