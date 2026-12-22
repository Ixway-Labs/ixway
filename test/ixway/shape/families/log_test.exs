defmodule Ixway.Shape.Families.LogTest do
  @moduledoc """
  The lossless log family: a self-verifying byte-inverse over log-shaped
  text, reporting under the estimator's `:log` name and floors, so the
  number it measures can replace the ratio the estimator assumed.
  """

  # The family is pure, but the last describe configures `Ixway.Shape`'s
  # family list through the application env, which any concurrent test that
  # reaches the `:shape` arm would read.
  use ExUnit.Case, async: false

  alias Ixway.Observe.WouldCompress
  alias Ixway.Shape
  alias Ixway.Shape.Families.Log
  alias Ixway.Shape.Sessions
  alias Ixway.Shape.Splicer
  alias Ixway.ShapingSettings

  @floor 1 - 0.15

  ## Hand-built samples

  defp stamp(i) do
    minute = 15 + div(i, 60)
    second = rem(i, 60)
    millis = rem(i * 137, 1000)

    "2026-08-20T10:#{pad(minute, 2)}:#{pad(second, 2)}.#{pad(millis, 3)}Z"
  end

  defp pad(n, width), do: String.pad_leading(Integer.to_string(n), width, "0")

  # A container log: ISO timestamps to the millisecond, mostly health
  # checks, the odd warning and order.
  defp container_log(lines \\ 120) do
    Enum.map_join(0..(lines - 1), "\n", fn i ->
      cond do
        rem(i, 17) == 5 ->
          "#{stamp(i)} WARN  [pool-2-thread-1] c.e.cache.Refresher - cache refresh slow: 812ms"

        rem(i, 23) == 11 ->
          "#{stamp(i)} INFO  [http-nio-8080-exec-3] c.e.api.Orders - POST /orders 201 id=#{1000 + i} 23ms"

        true ->
          "#{stamp(i)} INFO  [http-nio-8080-exec-1] c.e.api.Health - GET /health 200 1ms"
      end
    end) <> "\n"
  end

  # A Python traceback ending in RecursionError: one frame pair, forty times.
  defp recursion_traceback do
    frames =
      Enum.map_join(1..40, "\n", fn _i ->
        "  File \"/app/lib/tree.py\", line 42, in walk\n    return walk(node.child, depth + 1)"
      end)

    "Traceback (most recent call last):\n" <>
      "  File \"/app/main.py\", line 12, in <module>\n    run()\n" <>
      "  File \"/app/lib/tree.py\", line 31, in run\n    walk(root, 0)\n" <>
      frames <> "\nRecursionError: maximum recursion depth exceeded\n"
  end

  # A traceback with nothing repeated, padded past the byte floor with
  # distinct frames: log-shaped, and nothing to fold.
  defp plain_traceback do
    frames =
      Enum.map_join(1..12, "\n", fn i ->
        "  File \"/usr/lib/python3.12/site-packages/pkg#{i}/module#{i}.py\", line #{100 + i * 7}, in call_#{i}\n    value_#{i} = step_#{i}(payload, retries=#{i})"
      end)

    "Traceback (most recent call last):\n" <> frames <> "\nValueError: bad payload\n"
  end

  defp jvm_trace do
    classes = ~w(ConstructorResolver AbstractAutowireCapableBeanFactory AbstractBeanFactory
      DefaultSingletonBeanRegistry SimpleInstantiationStrategy)

    frames =
      Enum.map_join(1..16, "\n", fn i ->
        class = Enum.at(classes, rem(i, length(classes)))

        "\tat org.springframework.beans.factory.support.#{class}.method#{i}(#{class}.java:#{100 + i})"
      end)

    "Exception in thread \"main\" java.lang.IllegalStateException: Cannot load driver class\n" <>
      frames <> "\n\t... 11 more\n"
  end

  describe "the behaviour" do
    test "reports under the estimator's name for this fold" do
      assert Log.family() == :log
      assert WouldCompress.family(container_log()) == Log.family()
    end

    test "a log past the floors is applicable and shapes to a folded form that expands back" do
      text = container_log()

      assert Log.applicable?(text, :string)
      assert {:ok, folded} = Log.shape(text, :string)
      assert byte_size(folded) <= @floor * byte_size(text)
      assert Log.expand(folded) == {:ok, text}
    end

    test "same input, byte-identical output" do
      text = container_log()
      assert Log.shape(text, :string) == Log.shape(text, :string)
      assert Log.fold(text) == Log.fold(text)
    end
  end

  describe "what the folds look like" do
    test "a repeated frame pair becomes one pair with a block count" do
      assert {:ok, folded} = Log.fold(recursion_traceback())
      assert folded =~ "    return walk(node.child, depth + 1) ⟨2 lines ×40⟩"
      refute folded =~ "⟨×"
      assert byte_size(folded) < 0.15 * byte_size(recursion_traceback())
    end

    test "health checks under one full line become a column of timestamps" do
      assert {:ok, folded} = Log.fold(container_log())
      [first | rest] = String.split(folded, "\n", trim: true)

      assert first =~ ~r/^2026-08-20T10:15:00\.000Z INFO/
      assert Enum.count(rest, &(&1 =~ ~r/^⟨=17⟩\d\d\.\d{3}Z⟨\d+=⟩$/)) > 80
    end

    test "a reference never cuts inside a word or a character" do
      text =
        jvm_trace() <>
          "ERROR wörter: ünïcödé-mässage ✓ — première\nERROR wörter: ünïcödé-mässage ✗ — deuxième\n"

      lines = String.split(text, "\n")
      assert {:ok, folded} = Log.fold(text)

      folded
      |> String.split("\n")
      |> Enum.zip(lines)
      |> Enum.each(fn {folded_line, original} ->
        case Regex.run(~r/^⟨=(\d+)⟩/, folded_line) do
          [_all, k] ->
            k = String.to_integer(k)
            assert String.valid?(binary_part(original, 0, k))
            refute alnum?(:binary.at(original, k - 1)) and alnum?(:binary.at(original, k))

          nil ->
            :ok
        end
      end)

      assert folded =~ "⟨=46⟩"
      # The unicode pair cuts before the check mark, never inside it.
      assert folded =~ ~r/⟨=\d+⟩✗ — deuxième/
    end

    test "a run that would not save bytes is left alone" do
      text = container_log() <> "\n\n\n2026-08-20T10:17:00.000Z INFO  done\n"
      assert {:ok, folded} = Log.fold(text)
      # Three blank lines are cheaper than ` ⟨×3⟩`.
      assert folded =~ "\n\n\n\n2026-08-20T10:17:00.000Z INFO  done\n"
      assert Log.expand(folded) == {:ok, text}
    end

    test "a line repeated inside a repeated block carries both counts" do
      block =
        ["[INFO] worker-1: flushed 512 records to sink"] ++
          List.duplicate("[INFO] worker-1: heartbeat ok", 6)

      text = block |> List.duplicate(4) |> List.flatten() |> Enum.join("\n")

      assert {:ok, folded} = Log.fold(text)

      assert folded ==
               "[INFO] worker-1: flushed 512 records to sink\n⟨=17⟩heartbeat ok ⟨×6⟩ ⟨7 lines ×4⟩"

      assert Log.expand(folded) == {:ok, text}
    end
  end

  defp alnum?(byte), do: byte in ?0..?9 or byte in ?a..?z or byte in ?A..?Z or byte >= 0x80

  describe "what is not a candidate" do
    test "a log under the 512-byte floor" do
      text = container_log(4)
      assert byte_size(text) < 512
      assert WouldCompress.family(text) == :log

      refute Log.applicable?(text, :string)
      assert Log.shape(text, :string) == :skip
    end

    test "JSON, prose, and search output" do
      rows = for i <- 1..20, do: %{"id" => i, "level" => "INFO", "msg" => "GET /health 200"}

      for text <- [
            Jason.encode!(rows),
            String.duplicate("plain words without a level or a stamp.\n", 30),
            Enum.map_join(1..30, "\n", &"lib/ixway/observe/mod_#{&1}.ex:#{&1}: def call(conn)")
          ] do
        assert byte_size(text) >= 512
        refute WouldCompress.family(text) == :log
        refute Log.applicable?(text, :string)
        assert Log.shape(text, :string) == :skip
      end
    end

    test "a log with nothing repeated is applicable and skipped" do
      text = plain_traceback()
      assert byte_size(text) >= 512
      assert Log.applicable?(text, :string)
      assert Log.shape(text, :string) == :skip
      assert Log.fold(text) == :skip
    end

    test "a log under the 15% floor is skipped" do
      # Long distinct payloads under short shared stamps.
      text =
        Enum.map_join(0..39, "\n", fn i ->
          "#{stamp(i)} INFO payload=" <> Base.encode16(:crypto.hash(:sha256, "#{i}"))
        end)

      assert Log.applicable?(text, :string)
      assert Log.shape(text, :string) == :skip
    end

    test "a log carrying the marker's brackets is refused outright" do
      text = container_log() <> "2026-08-20T10:17:00.000Z INFO  math: ⟨a|b⟩ = 0\n"
      assert Log.applicable?(text, :string)
      assert Log.fold(text) == :skip
      assert Log.shape(text, :string) == :skip
    end
  end

  describe "the inverse marker" do
    test "a folded text is not a candidate again" do
      {:ok, folded} = Log.fold(container_log())
      assert Log.fold(folded) == :skip
      assert Log.shape(folded, :string) == :skip
    end

    test "text with no marker expands to itself" do
      assert Log.expand(plain_traceback()) == {:ok, plain_traceback()}
      assert Log.expand("") == {:ok, ""}
      assert Log.expand("a\r\nb\r\n") == {:ok, "a\r\nb\r\n"}
    end

    test "a marker that is malformed or misplaced is an error, not a guess" do
      for text <- [
            "first line\nsecond ⟨×1⟩",
            "first line\nsecond ⟨×03⟩",
            "first line\nsecond ⟨×3⟩⟩",
            "first line\nsecond ⟨×+3⟩",
            "⟨=4⟩ on the first line",
            "short\n⟨=99⟩ longer than the line above",
            "short\nrest⟨99=⟩",
            "only one line before\nsecond ⟨3 lines ×2⟩",
            "a stray ⟨ bracket",
            "a stray ⟩ bracket",
            "first line\nsecond ⟨×3⟩ trailing"
          ] do
        assert Log.expand(text) == :error, inspect(text)
      end
    end

    test "the grammar composes: references, a run, and a carriage return on one line" do
      line = "2026-08-20T10:15:00.000Z INFO  [exec-1] c.e.api.Health - GET /health 200 1ms"
      tail = String.slice(line, 24..-1//1)
      folded = line <> "\r\n⟨=17⟩01.137Z⟨#{byte_size(tail)}=⟩ ⟨×3⟩\r\n"

      expected =
        line <> "\r\n" <> String.duplicate("2026-08-20T10:15:01.137Z" <> tail <> "\r\n", 3)

      assert Log.expand(folded) == {:ok, expected}
      # And the fold produces exactly that from the expansion.
      assert Log.fold(expected) == {:ok, folded}
    end
  end

  describe "array-form content" do
    test "a single text block is folded in place, other members kept" do
      text = container_log()
      block = %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}

      assert Log.applicable?([block], :array)
      assert {:ok, [shaped]} = Log.shape([block], :array)
      assert shaped["cache_control"] == %{"type" => "ephemeral"}
      assert shaped["type"] == "text"
      assert Log.expand(shaped["text"]) == {:ok, text}
    end

    test "several text blocks, an image, or an empty list are declined" do
      text_block = %{"type" => "text", "text" => container_log()}
      image = %{"type" => "image", "source" => %{"type" => "base64", "data" => "AA=="}}

      for value <- [[text_block, text_block], [text_block, image], [image], []] do
        refute Log.applicable?(value, :array)
        assert Log.shape(value, :array) == :skip
      end
    end

    test "a string is not array-form and a list is not string-form" do
      text = container_log()
      refute Log.applicable?(text, :array)
      refute Log.applicable?([%{"type" => "text", "text" => text}], :string)
      assert Log.shape(text, :array) == :skip
      assert Log.shape([%{"type" => "text", "text" => text}], :string) == :skip
    end
  end

  describe "round trip over generated logs" do
    # No StreamData here: a seeded generator of logs with the shapes the
    # folds care about — runs of one line and of frame blocks, stamps that
    # share a prefix, messages that share a suffix, unicode, blank lines,
    # lines longer than any marker count, the marker's own brackets, CRLF,
    # and a trailing newline or not.
    @levels ~w(INFO WARN ERROR DEBUG TRACE)
    @loggers ~w(c.e.api.Health c.e.api.Orders c.e.cache.Refresher com.example.Pipeline)
    @messages [
      "GET /health 200 1ms",
      "POST /orders 201 23ms",
      "cache refresh slow: 812ms",
      "processed batch (12 items) in 40ms",
      "connection reset by peer, retrying in 5s",
      "日本語のメッセージ ✓ état — fin",
      "heartbeat ok",
      "",
      "  indented continuation"
    ]

    defp rand(state, bound) do
      {value, state} = :rand.uniform_s(bound, state)
      {value - 1, state}
    end

    defp rand_elem(state, list) do
      {index, state} = rand(state, length(list))
      {Enum.at(list, index), state}
    end

    defp gen_stamped(state, i) do
      {level, state} = rand_elem(state, @levels)
      {logger, state} = rand_elem(state, @loggers)
      {message, state} = rand_elem(state, @messages)
      {thread, state} = rand(state, 3)
      {"#{stamp(i)} #{level}  [exec-#{thread}] #{logger} - #{message}", state}
    end

    defp gen_bare(state, _i) do
      {level, state} = rand_elem(state, @levels)
      {message, state} = rand_elem(state, @messages)
      {worker, state} = rand(state, 3)
      {"[#{level}] worker-#{worker}: #{message}", state}
    end

    defp gen_frame_block(state, i) do
      {shape, state} = rand(state, 3)

      block =
        case shape do
          0 ->
            [
              "  File \"/app/lib/tree.py\", line #{40 + i}, in walk",
              "    return walk(node.child, depth + 1)"
            ]

          1 ->
            [
              "  File \"/app/lib/tree.py\", line #{40 + i}, in walk",
              "    return walk(node.child, depth + 1)",
              "    ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^"
            ]

          2 ->
            [
              "\tat org.springframework.beans.factory.support.Resolver.instantiate(Resolver.java:#{600 + i})"
            ]
        end

      {block, state}
    end

    # One block of the log: a run of a line or a frame block, a distinct
    # line, a blank, an oversized line, or (rarely) a line with a bracket.
    defp gen_block(state, i, style) do
      {roll, state} = rand(state, 100)
      {n, state} = rand(state, 40)

      cond do
        roll < 30 ->
          {line, state} = gen_line(state, i, style)
          {List.duplicate(line, n + 1), state}

        roll < 45 ->
          {block, state} = gen_frame_block(state, i)
          {List.flatten(List.duplicate(block, n + 1)), state}

        roll < 85 ->
          {line, state} = gen_line(state, i, style)
          {[line], state}

        roll < 92 ->
          {[""], state}

        roll < 98 ->
          {level, state} = rand_elem(state, @levels)
          {["#{level} " <> String.duplicate("x", 2_000)], state}

        true ->
          {line, state} = gen_line(state, i, style)
          {[line <> " ⟨note⟩"], state}
      end
    end

    defp gen_line(state, i, :stamped), do: gen_stamped(state, i)
    defp gen_line(state, i, :bare), do: gen_bare(state, i)

    defp gen_log(seed) do
      state = :rand.seed_s(:exsss, {seed, 19, 23})
      {style, state} = rand_elem(state, [:stamped, :stamped, :bare])
      {blocks, state} = rand(state, 26)

      {lines, state} =
        Enum.flat_map_reduce(1..(blocks + 5), state, fn i, state -> gen_block(state, i, style) end)

      {crlf, state} = rand(state, 4)
      {trailing, _state} = rand(state, 2)
      eol = if crlf == 0, do: "\r\n", else: "\n"

      Enum.join(lines, eol) <> if(trailing == 0, do: eol, else: "")
    end

    test "fold/1 and expand/1 are inverses and shape/2 agrees, on 300 logs" do
      totals =
        for seed <- 1..300, reduce: %{shaped: 0, crlf: 0, refused: 0} do
          totals ->
            text = gen_log(seed)
            bracketed? = String.contains?(text, ["⟨", "⟩"])

            case Log.fold(text) do
              {:ok, folded} ->
                refute bracketed?, "seed #{seed}"
                assert Log.expand(folded) == {:ok, text}, "seed #{seed}"
                assert byte_size(folded) <= @floor * byte_size(text), "seed #{seed}"
                assert Log.fold(text) == {:ok, folded}, "seed #{seed}"
                assert String.valid?(folded), "seed #{seed}"

                # The behaviour is the fold behind the estimator's floors.
                if Log.applicable?(text, :string) do
                  assert Log.shape(text, :string) == {:ok, folded}, "seed #{seed}"
                else
                  assert Log.shape(text, :string) == :skip, "seed #{seed}"
                end

                %{
                  totals
                  | shaped: totals.shaped + 1,
                    crlf: totals.crlf + if(String.contains?(text, "\r\n"), do: 1, else: 0)
                }

              :skip ->
                assert Log.shape(text, :string) == :skip, "seed #{seed}"
                %{totals | refused: totals.refused + if(bracketed?, do: 1, else: 0)}
            end
        end

      # The property is vacuous if the floors skip everything, or if no
      # generated log exercised the refusal or the CRLF path.
      assert totals.shaped > 150
      assert totals.crlf > 20
      assert totals.refused > 10
    end
  end

  describe "through Ixway.Shape.apply/4" do
    setup do
      previous = Application.get_env(:ixway, Shape)
      # A generous deadline: this proves the family's output rides the
      # pipeline, not that it fits the budget on a loaded test node.
      Application.put_env(:ixway, Shape, families: [Log], deadline_ms: 5_000)

      ShapingSettings.enable()
      Sessions.reset()

      on_exit(fn ->
        ShapingSettings.reset()

        case previous do
          nil -> Application.delete_env(:ixway, Shape)
          config -> Application.put_env(:ixway, Shape, config)
        end
      end)

      :ok
    end

    defp body(text) do
      Jason.encode!(%{
        "model" => "m",
        "messages" => [
          %{"role" => "user", "content" => "tail the log"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "bash", "input" => %{}}]
          },
          %{
            "role" => "user",
            "content" => [
              %{"type" => "tool_result", "tool_use_id" => "t1", "content" => text},
              %{"type" => "tool_result", "tool_use_id" => "t2", "content" => "short"},
              %{
                "type" => "tool_result",
                "tool_use_id" => "t3",
                "content" => [%{"type" => "text", "text" => text}]
              }
            ]
          }
        ]
      })
    end

    test "a string-form and an array-form block are shaped; every other byte is the client's" do
      text = container_log()
      raw = body(text)

      result = Shape.apply(raw, :messages, %{id: "log-apply", source: "client_header"}, nil)

      assert result.outcome == :shaped
      assert result.arm == :shape
      assert result.candidates == 3
      assert byte_size(result.body) < byte_size(raw)

      assert [
               %{message_index: 2, block_index: 0, kind: :string, family: :log} = first,
               %{message_index: 2, block_index: 2, kind: :array, family: :log} = third
             ] = result.blocks

      assert first.bytes_after < first.bytes_before
      assert third.bytes_after < third.bytes_before

      # The forwarded body is valid JSON whose shaped content expands back to
      # the original text, in both wire forms.
      forwarded = Jason.decode!(result.body)
      [string_block, short_block, array_block] = Enum.at(forwarded["messages"], 2)["content"]

      assert Log.expand(string_block["content"]) == {:ok, text}
      assert short_block["content"] == "short"
      assert [%{"type" => "text", "text" => folded}] = array_block["content"]
      assert Log.expand(folded) == {:ok, text}

      # Byte fidelity outside the spans: putting the client's own span bytes
      # back into the shaped body reproduces the client's body exactly.
      {:ok, in_spans} = Splicer.scan(raw)
      {:ok, out_spans} = Splicer.scan(result.body)
      assert length(in_spans) == 3 and length(out_spans) == 3

      restored =
        Splicer.splice(
          result.body,
          Enum.zip_with(out_spans, in_spans, fn out, orig -> {out, Splicer.slice(raw, orig)} end)
        )

      assert restored == raw
    end

    test "a body whose logs hold nothing to fold forwards the client's own bytes" do
      raw = body(plain_traceback())

      result = Shape.apply(raw, :messages, %{id: "log-apply", source: "client_header"}, nil)

      assert result.outcome == :unchanged
      assert result.body == raw
      assert result.blocks == []
    end
  end
end
