defmodule Ixway.Shape.Families.SearchTest do
  @moduledoc """
  The lossless search family: grep rows regrouped into ripgrep's heading
  form by a self-verifying byte-inverse, reporting under the estimator's
  `:search` name and floors so the projected saving and the delivered one
  describe one thing.
  """

  # The family is pure, but the last describe configures `Ixway.Shape`'s
  # family list through the application env, which any concurrent test that
  # reaches the `:shape` arm would read.
  use ExUnit.Case, async: false

  alias Ixway.Observe.WouldCompress
  alias Ixway.Shape
  alias Ixway.Shape.Families.Search
  alias Ixway.Shape.Sessions
  alias Ixway.Shape.Splicer
  alias Ixway.ShapingSettings

  @floor 1 - 0.15

  @paths [
    "lib/ixway/shape.ex",
    "lib/ixway/shape/families/compaction.ex",
    "lib/ixway/observe/would_compress.ex",
    "test/ixway/shape/splicer_test.exs",
    "lib/ixway_web/plugs/gateway.ex",
    "docs/architecture.md",
    "assets/js/app.js",
    "config/runtime.exs"
  ]

  @code [
    "  defp search_line?(line) do",
    "    case String.split(line, \":\", parts: 3) do",
    "      [path, number, _rest] -> path_like?(path) and line_number?(number)",
    "  @spec fold(text :: binary()) :: {:ok, binary()} | :skip",
    "  # `path:line:` or `path:line:col:` — grep and ripgrep's line shape.",
    "      {:ok, %{\"content\" => parts}} when is_list(parts) -> join_parts(parts)",
    "    majority?(lines, total, &search_line?/1) -> :search"
  ]

  # A ripgrep run: `files` files with `per_file` matches each, line numbers
  # climbing, text drawn from `@code`.
  defp rg(files, per_file, opts \\ []) do
    newline = Keyword.get(opts, :newline, "\n")
    col? = Keyword.get(opts, :col, false)
    text = Keyword.get(opts, :text, &Enum.at(@code, rem(&1, length(@code))))

    lines =
      for f <- 0..(files - 1), m <- 1..per_file do
        path = Enum.at(@paths, rem(f, length(@paths))) |> String.replace(".ex", "_#{f}.ex")
        col = if col?, do: "#{rem(m * 7, 40) + 1}:", else: ""
        "#{path}:#{m * 13 + f}:#{col}#{text.(f + m)}"
      end

    Enum.join(lines, newline) <> newline
  end

  describe "the behaviour" do
    test "reports under the estimator's name for this fold" do
      assert Search.family() == :search
      assert WouldCompress.family(rg(20, 3)) == Search.family()
    end

    test "a ripgrep run past the floors is applicable and shapes to the heading form" do
      text = rg(20, 3)
      assert byte_size(text) >= 512

      assert Search.applicable?(text, :string)
      assert {:ok, folded} = Search.shape(text, :string)
      assert String.starts_with?(folded, "lib/ixway/shape_0.ex\n13:")
      assert byte_size(folded) <= @floor * byte_size(text)
      assert Search.expand(folded) == {:ok, text}
    end

    test "same input, byte-identical output" do
      text = rg(12, 4)
      assert Search.shape(text, :string) == Search.shape(text, :string)
      assert Search.fold(text) == Search.fold(text)
    end
  end

  describe "the grammar" do
    test "consecutive rows share one header; every other line is verbatim and ends the group" do
      input =
        Enum.join(
          [
            "lib/ixway/shape/a.ex:1:one",
            "lib/ixway/shape/a.ex:2:two:with:colons",
            "lib/ixway/shape/a.ex:3:5:col form",
            "--",
            "lib/ixway/shape/b.ex:7:seven",
            "lib/ixway/shape/a.ex:9:back to a",
            "Binary file x matches",
            "lib/ixway/shape/b.ex:8:eight"
          ],
          "\n"
        )

      expected =
        Enum.join(
          [
            "lib/ixway/shape/a.ex",
            "1:one",
            "2:two:with:colons",
            "3:5:col form",
            "--",
            "lib/ixway/shape/b.ex",
            "7:seven",
            "lib/ixway/shape/a.ex",
            "9:back to a",
            "Binary file x matches",
            "lib/ixway/shape/b.ex",
            "8:eight"
          ],
          "\n"
        )

      assert Search.fold(input) == {:ok, expected}
      assert Search.expand(expected) == {:ok, input}
    end

    test "the split is at the first colon: a colon-bearing path is not a row, a colon in the text is" do
      windows = "C:\\src\\ixway\\shape.ex:12:not a match row here"
      context = "lib/ixway/shape.ex-11-a ripgrep context line"
      spaced = "lib/with space/shape.ex:12:refused path"
      plus = "lib/ixway/shape.ex:+12:not digits"

      input =
        Enum.join(
          [windows, context, spaced, plus] ++
            for(n <- 1..6, do: "lib/ixway/shape/family.ex:#{n}:see file.ex:#{n * 3} and 10:15:30"),
          "\n"
        )

      assert {:ok, folded} = Search.fold(input)
      assert Search.expand(folded) == {:ok, input}

      # The four odd lines went through untouched; the six rows folded under
      # one header with their colon-bearing text intact.
      assert String.starts_with?(
               folded,
               windows <> "\n" <> context <> "\n" <> spaced <> "\n" <> plus
             )

      assert folded =~
               "\nlib/ixway/shape/family.ex\n1:see file.ex:3 and 10:15:30\n2:see file.ex:6"
    end

    test "CRLF: the carriage return stays on the row, the header never gains one" do
      text = rg(8, 4, newline: "\r\n")

      assert {:ok, folded} = Search.fold(text)
      assert folded =~ "lib/ixway/shape_0.ex\n13:"
      assert folded =~ "\r\n"
      refute folded =~ "shape_0.ex\r\n"
      assert Search.expand(folded) == {:ok, text}
    end

    test "with and without a trailing newline" do
      with_newline = rg(8, 4)
      without = String.trim_trailing(with_newline, "\n")

      assert {:ok, folded} = Search.fold(with_newline)
      assert String.ends_with?(folded, "\n")
      assert Search.expand(folded) == {:ok, with_newline}

      assert {:ok, folded} = Search.fold(without)
      refute String.ends_with?(folded, "\n")
      assert Search.expand(folded) == {:ok, without}
    end

    test "column form is carried inside the row, never parsed" do
      text = rg(10, 4, col: true)
      assert {:ok, folded} = Search.fold(text)
      assert folded =~ "\n13:8:    case String.split(line, \":\", parts: 3) do\n"
      assert Search.expand(folded) == {:ok, text}
    end

    test "unicode in paths and text" do
      text =
        Enum.map_join(1..8, "\n", fn n -> "lib/héllo/wörld.ex:#{n}:日本語 ✓ — “quotes” #{n}" end)

      assert {:ok, folded} = Search.fold(text)
      assert String.starts_with?(folded, "lib/héllo/wörld.ex\n1:日本語 ✓")
      assert Search.expand(folded) == {:ok, text}
    end
  end

  describe "the ambiguity guard" do
    test "a non-match line that would read back as a row refuses the whole fold" do
      for stray <- ["12:foo", "10:15:30 a timestamp", "0:"] do
        text = rg(10, 4) <> stray <> "\n" <> rg(10, 4)

        assert Search.fold(text) == :skip, stray
        assert Search.shape(text, :string) == :skip, stray
      end
    end

    test "text already in heading form is neither detected nor folded" do
      {:ok, folded} = Search.fold(rg(20, 3))

      refute WouldCompress.family(folded) == :search
      refute Search.applicable?(folded, :string)
      assert Search.fold(folded) == :skip
    end

    test "expand refuses a row with no header active, and is the identity on header-free text" do
      assert Search.expand("12:stray\nlib/a.ex\n1:x") == :error
      assert Search.expand("lib/a.ex\n1:x\n--\n2:y") == :error

      prose = "plain words\nmore words: with colons\n--\nlib/a.ex\n"
      assert Search.expand(prose) == {:ok, prose}
      assert Search.expand("") == {:ok, ""}
    end
  end

  describe "what is not a candidate" do
    test "prose, JSON, and a log" do
      for text <- [
            String.duplicate("plain words, no structure to fold.\n", 30),
            Jason.encode!(for i <- 1..40, do: %{"id" => i, "path" => "lib/a.ex:#{i}:x"}),
            String.duplicate("2026-08-20T10:15:30Z INFO lib/a.ex:12: started\n", 20)
          ] do
        assert byte_size(text) >= 512
        refute Search.applicable?(text, :string)
        assert Search.shape(text, :string) == :skip
      end
    end

    test "a search run under the 512-byte floor" do
      text = rg(1, 5)
      assert byte_size(text) < 512
      assert WouldCompress.family(text) == :search

      refute Search.applicable?(text, :string)
      assert Search.shape(text, :string) == :skip
      # The pure fold has no byte floor; that is the family's and the estimator's.
      assert {:ok, _folded} = Search.fold(text)
    end

    test "one match per file is byte-neutral, so it is skipped" do
      text = rg(30, 1)

      assert Search.applicable?(text, :string)
      assert Search.shape(text, :string) == :skip
      assert Search.fold(text) == :skip
    end

    test "long match lines under short paths do not reach the 15% floor" do
      long = fn n -> String.duplicate("x", 200) <> "#{n}" end
      text = Enum.map_join(1..12, "\n", fn n -> "a.ex:#{n}:#{long.(n)}" end)

      assert Search.applicable?(text, :string)
      assert Search.shape(text, :string) == :skip
      assert Search.fold(text) == :skip
    end
  end

  describe "array-form content" do
    test "a single text block is folded in place, other members kept" do
      text = rg(20, 3)
      block = %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}

      assert Search.applicable?([block], :array)
      assert {:ok, [shaped]} = Search.shape([block], :array)
      assert shaped["cache_control"] == %{"type" => "ephemeral"}
      assert shaped["type"] == "text"
      assert Search.expand(shaped["text"]) == {:ok, text}
    end

    test "several text blocks, an image, or an empty list are declined" do
      text_block = %{"type" => "text", "text" => rg(20, 3)}
      image = %{"type" => "image", "source" => %{"type" => "base64", "data" => "AA=="}}

      for value <- [[text_block, text_block], [text_block, image], [image], []] do
        refute Search.applicable?(value, :array)
        assert Search.shape(value, :array) == :skip
      end
    end

    test "a string is not array-form and a list is not string-form" do
      text = rg(20, 3)
      refute Search.applicable?(text, :array)
      refute Search.applicable?([%{"type" => "text", "text" => text}], :string)
      assert Search.shape(text, :array) == :skip
      assert Search.shape([%{"type" => "text", "text" => text}], :string) == :skip
    end
  end

  describe "round trip over generated output" do
    # No StreamData here: a seeded generator of search runs with awkward
    # content — paths with dots, dashes, unicode and (refused) spaces, text
    # carrying colons, `digits:digits`, `file.ex:12`, paths, `--` and empty
    # text, column form, ripgrep separators and context lines, binary-file
    # notes, Windows paths, non-consecutive repeats of a file, CRLF, and a
    # missing trailing newline. Never a non-match line that starts with
    # digits and a colon: that is the guard's case, tested on its own above.
    @gen_dirs ~w(lib src lib/ixway/observe test/support assets/js docs/adr .github) ++
                ["héllo/wörld", "a-b.c/d_e"]
    @gen_names ~w(shape.ex would_compress.ex index.tsx README.md .gitignore Makefile.in) ++
                 ["naïve.ex", "x-y.z"]
    @gen_text [
      "",
      "  defp search_line?(line) do",
      "12:34",
      "see file.ex:12 inside text",
      "--",
      "lib/other.ex",
      "日本語: ✓ unicode: text",
      "  # TODO: fix",
      "::",
      "a:b:c:d",
      "0:",
      "\t\tindent",
      String.duplicate("a long line of matched text with many words in it ", 4)
    ]
    @gen_odd [
      "--",
      "",
      "Binary file target/app matches",
      "lib/alone.ex",
      "C:\\Users\\x\\y.ex:12:windows path",
      "lib/foo.ex-12-a context line",
      "path with space.ex:3:refused",
      "lib/foo.ex:+12:plus sign"
    ]

    defp rand(state, bound) do
      {value, state} = :rand.uniform_s(bound, state)
      {value - 1, state}
    end

    defp rand_elem(state, list) do
      {index, state} = rand(state, length(list))
      {Enum.at(list, index), state}
    end

    defp gen_path(state) do
      {dir, state} = rand_elem(state, @gen_dirs)
      {name, state} = rand_elem(state, @gen_names)
      {dir <> "/" <> name, state}
    end

    defp gen_rows(state, path, count, col?) do
      Enum.map_reduce(1..count, state, fn n, s ->
        {text, s} = rand_elem(s, @gen_text)
        {col, s} = rand(s, 120)
        col = if col?, do: "#{col + 1}:", else: ""
        {"#{path}:#{n * 3}:#{col}#{text}", s}
      end)
    end

    defp gen_lines(state, 0, acc), do: {acc, state}

    defp gen_lines(state, files, acc) do
      {path, state} = gen_path(state)
      {count, state} = rand(state, 10)
      {col?, state} = rand(state, 3)
      {rows, state} = gen_rows(state, path, count + 1, col? == 0)
      {odd, state} = rand(state, 4)

      {extra, state} =
        if odd == 0 do
          {line, s} = rand_elem(state, @gen_odd)
          {[line], s}
        else
          {[], state}
        end

      gen_lines(state, files - 1, [extra, rows | acc])
    end

    defp gen_run(seed) do
      state = :rand.seed_s(:exsss, {seed, 13, 17})
      {files, state} = rand(state, 25)
      {lines, state} = gen_lines(state, files + 1, [])
      {crlf, state} = rand(state, 4)
      {trailing, _state} = rand(state, 2)

      newline = if crlf == 0, do: "\r\n", else: "\n"
      text = lines |> Enum.reverse() |> List.flatten() |> Enum.join(newline)
      if trailing == 0, do: text <> newline, else: text
    end

    test "expand(fold(text)) == text, shape/2 agrees with the floors, on 300 runs" do
      shaped =
        for seed <- 1..300, reduce: 0 do
          shaped ->
            text = gen_run(seed)
            candidate? = byte_size(text) >= 512 and WouldCompress.family(text) == :search

            case Search.fold(text) do
              {:ok, folded} ->
                assert Search.expand(folded) == {:ok, text}, "seed #{seed}"
                assert byte_size(folded) <= @floor * byte_size(text), "seed #{seed}"
                assert Search.fold(text) == {:ok, folded}, "seed #{seed}"

                expected = if candidate?, do: {:ok, folded}, else: :skip
                assert Search.shape(text, :string) == expected, "seed #{seed}"
                if candidate?, do: shaped + 1, else: shaped

              :skip ->
                assert Search.shape(text, :string) == :skip, "seed #{seed}"
                shaped
            end
        end

      # The property is vacuous if the floors skip everything.
      assert shaped > 150
    end
  end

  describe "through Ixway.Shape.apply/4" do
    setup do
      previous = Application.get_env(:ixway, Shape)
      # A generous deadline: this proves the family's output rides the
      # pipeline, not that it fits the budget on a loaded test node.
      Application.put_env(:ixway, Shape, families: [Search], deadline_ms: 5_000)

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
          %{"role" => "user", "content" => "find it"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "Grep", "input" => %{}}]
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
      text = rg(20, 3, col: true)
      raw = body(text)

      result = Shape.apply(raw, :messages, %{id: "search-apply", source: "client_header"}, nil)

      assert result.outcome == :shaped
      assert result.arm == :shape
      assert result.candidates == 3
      assert byte_size(result.body) < byte_size(raw)

      assert [
               %{message_index: 2, block_index: 0, kind: :string, family: :search} = first,
               %{message_index: 2, block_index: 2, kind: :array, family: :search} = third
             ] = result.blocks

      assert first.bytes_after < first.bytes_before
      assert third.bytes_after < third.bytes_before

      # The forwarded body is valid JSON whose shaped content expands back to
      # the original text, in both wire forms.
      forwarded = Jason.decode!(result.body)
      [string_block, short_block, array_block] = Enum.at(forwarded["messages"], 2)["content"]

      assert Search.expand(string_block["content"]) == {:ok, text}
      assert short_block["content"] == "short"
      assert [%{"type" => "text", "text" => folded}] = array_block["content"]
      assert Search.expand(folded) == {:ok, text}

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

    test "a body whose search output is one match per file forwards the client's own bytes" do
      raw = body(rg(30, 1))

      result = Shape.apply(raw, :messages, %{id: "search-apply", source: "client_header"}, nil)

      assert result.outcome == :unchanged
      assert result.body == raw
      assert result.blocks == []
    end
  end
end
