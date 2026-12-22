defmodule Ixway.Shape.Families.DiffTest do
  @moduledoc """
  The `:diff` family: a lossless, self-verifying fold of the derivable
  `---`/`+++` lines of a git diff. Most realistic diffs cannot clear the 15%
  floor and settle as `:skip`; the tests assert that honestly, and reserve
  `:shaped` for the many-small-files shape that does clear it.
  """

  # The family is pure, but the last describe configures `Ixway.Shape`'s
  # family list through the application env, which any concurrent test that
  # reaches the `:shape` arm would read.
  use ExUnit.Case, async: false

  alias Ixway.Observe.WouldCompress
  alias Ixway.Shape
  alias Ixway.Shape.Families.Diff
  alias Ixway.Shape.Sessions
  alias Ixway.Shape.Splicer
  alias Ixway.ShapingSettings

  @floor 1 - 0.15

  # A two-file refactor as `git diff` prints it: the shape Claude Code's Bash
  # tool returns. 1.9KB, 2 files — the fold saves 3.8% of it.
  @realistic """
  diff --git a/lib/ixway/observe/overview.ex b/lib/ixway/observe/overview.ex
  index 4c1e9a2..b7f03d1 100644
  --- a/lib/ixway/observe/overview.ex
  +++ b/lib/ixway/observe/overview.ex
  @@ -41,12 +41,14 @@ defmodule Ixway.Observe.Overview do
     @doc "The window start for a `:hour`, `:day`, or `:month` overview."
     @spec window_start(scope :: atom()) :: DateTime.t()
     def window_start(scope) do
  -    now = DateTime.utc_now()
  -    DateTime.add(now, -seconds(scope), :second)
  +    DateTime.utc_now()
  +    |> DateTime.add(-seconds(scope), :second)
  +    |> DateTime.truncate(:second)
     end

  -  defp seconds(:hour), do: 3_600
  -  defp seconds(:day), do: 86_400
  -  defp seconds(:month), do: 30 * 86_400
  +  defp seconds(:hour), do: 3600
  +  defp seconds(:day), do: 86_400
  +  defp seconds(:month), do: 30 * 86_400
  +  defp seconds(other), do: raise(ArgumentError, "unknown scope: \#{inspect(other)}")

     defp totals(rows) do
       Enum.reduce(rows, %{requests: 0, tokens: 0}, fn row, acc ->
  @@ -88,7 +90,7 @@ defmodule Ixway.Observe.Overview do
       end)
     end

  -  # Sum the priced legs only; UNPRICED rows carry a counterfactual.
  +  # Sum the priced legs only; an UNPRICED row carries a counterfactual.
     defp spend(rows) do
       rows
       |> Enum.reject(& &1.unpriced)
  diff --git a/test/ixway/observe/overview_test.exs b/test/ixway/observe/overview_test.exs
  index 9d0c4e7..1af2b38 100644
  --- a/test/ixway/observe/overview_test.exs
  +++ b/test/ixway/observe/overview_test.exs
  @@ -12,6 +12,11 @@ defmodule Ixway.Observe.OverviewTest do
       assert DateTime.diff(DateTime.utc_now(), Overview.window_start(:hour)) in 3599..3601
     end

  +  test "an unknown scope raises rather than defaulting" do
  +    assert_raise ArgumentError, ~r/unknown scope/, fn -> Overview.window_start(:week) end
  +  end
  +
  +  @tag :slow
     test "the month window is thirty days" do
       assert DateTime.diff(DateTime.utc_now(), Overview.window_start(:month)) >= 30 * 86_400 - 1
     end
  """

  # Where the fold does clear the floor: a one-line edit across many files.
  defp sweep(count, opts \\ []) do
    newline = Keyword.get(opts, :newline, "\n")

    for i <- 1..count, into: "" do
      path = "lib/ixway/observe/module_#{i}.ex"

      [
        "diff --git a/#{path} b/#{path}",
        "index #{hex(i)}..#{hex(i + 100)} 100644",
        "--- a/#{path}",
        "+++ b/#{path}",
        "@@ -1,3 +1,3 @@",
        " defmodule Module#{i} do",
        "-  @version \"1.0.0\"",
        "+  @version \"1.1.0\"",
        " end",
        ""
      ]
      |> Enum.join(newline)
    end
  end

  defp hex(n), do: :crypto.hash(:sha, "#{n}") |> Base.encode16(case: :lower) |> binary_part(0, 7)

  describe "the behaviour" do
    test "reports under the estimator's name, and agrees with its detection" do
      assert Diff.family() == :diff
      assert WouldCompress.family(@realistic) == :diff
      assert WouldCompress.family(sweep(14)) == :diff
      assert Diff.applicable?(@realistic, :string)
      assert Diff.applicable?(sweep(14), :string)
    end

    test "a many-small-files diff past the floors shapes to a folded diff that expands back" do
      text = sweep(14)

      assert {:ok, folded} = Diff.shape(text, :string)
      assert byte_size(folded) <= @floor * byte_size(text)
      assert Diff.expand(folded) == {:ok, text}

      # The output is still a diff a model reads: the header and index lines
      # are kept, only the derivable pair is gone.
      assert folded =~
               "diff --git a/lib/ixway/observe/module_1.ex b/lib/ixway/observe/module_1.ex"

      assert folded =~ "index #{hex(1)}..#{hex(101)} 100644\n@@ -1,3 +1,3 @@"
      refute folded =~ "--- a/"
      refute folded =~ "+++ b/"
      assert WouldCompress.family(folded) == :diff
    end

    test "same input, byte-identical output" do
      text = sweep(10)
      assert Diff.shape(text, :string) == Diff.shape(text, :string)
      assert Diff.fold_headers(text) == Diff.fold_headers(text)
    end
  end

  describe "the honest floor" do
    test "a realistic diff is applicable, but the fold cannot clear 15% and it is skipped" do
      assert byte_size(@realistic) >= 512
      assert Diff.applicable?(@realistic, :string)

      folded = Diff.fold_headers(@realistic)
      saved = byte_size(@realistic) - byte_size(folded)

      assert saved > 0
      assert saved < 0.15 * byte_size(@realistic)
      assert Diff.expand(folded) == {:ok, @realistic}
      assert Diff.fold(@realistic) == :skip
      assert Diff.shape(@realistic, :string) == :skip
    end

    test "the saving is fourteen bytes plus twice the path per file, and nothing from the hunks" do
      one_file = sweep(1)
      path = "lib/ixway/observe/module_1.ex"

      assert byte_size(one_file) - byte_size(Diff.fold_headers(one_file)) ==
               14 + 2 * byte_size(path)
    end

    test "a diff under the byte floor is not a candidate, however foldable" do
      text = sweep(1)
      assert byte_size(text) < 512
      assert {:ok, _folded} = Diff.fold(text)

      refute Diff.applicable?(text, :string)
      assert Diff.shape(text, :string) == :skip
    end
  end

  describe "what is not a candidate" do
    test "plain text, JSON, and search output" do
      rows = for i <- 1..20, do: %{"id" => i, "name" => "item-#{i}"}

      for text <- [
            String.duplicate("plain words, nothing to fold here.\n", 30),
            Jason.encode!(rows),
            Enum.map_join(
              1..40,
              "\n",
              &"lib/ixway/file_#{&1}.ex:#{&1}:  def call(conn, _opts) do"
            )
          ] do
        assert byte_size(text) >= 512
        refute WouldCompress.family(text) == :diff
        refute Diff.applicable?(text, :string)
        assert Diff.shape(text, :string) == :skip
      end
    end

    test "a plain `diff -u` has no git header to derive from and is left whole" do
      text =
        "--- old.txt\t2026-08-20 10:00:00\n+++ new.txt\t2026-08-20 10:01:00\n" <>
          Enum.map_join(1..30, "\n", &"@@ -#{&1},1 +#{&1},1 @@\n-line #{&1}\n+LINE #{&1}")

      assert byte_size(text) >= 512
      assert Diff.applicable?(text, :string)
      assert Diff.fold_headers(text) == text
      assert Diff.shape(text, :string) == :skip
    end

    test "a combined merge diff (`diff --cc`, `@@@`) is left whole" do
      text =
        "diff --cc lib/ixway/shape.ex\nindex 1111111,2222222..3333333\n--- a/lib/ixway/shape.ex\n+++ b/lib/ixway/shape.ex\n" <>
          Enum.map_join(
            1..20,
            "\n",
            &"@@@ -#{&1},3 -#{&1},3 +#{&1},4 @@@\n  context\n+ added on one side\n++added on both"
          )

      assert byte_size(text) >= 512
      assert Diff.fold_headers(text) == text
      assert Diff.shape(text, :string) == :skip
    end
  end

  describe "the inverse, section by section" do
    test "a modified file, a new file, a deleted file, and a rename with changes each fold and expand" do
      sections = [
        {"diff --git a/x.ex b/x.ex\nindex 1..2 100644\n--- a/x.ex\n+++ b/x.ex\n@@ -1 +1 @@\n-a\n+b\n",
         "diff --git a/x.ex b/x.ex\nindex 1..2 100644\n@@ -1 +1 @@\n-a\n+b\n"},
        {"diff --git a/n.ex b/n.ex\nnew file mode 100755\nindex 0000000..2 \n--- /dev/null\n+++ b/n.ex\n@@ -0,0 +1 @@\n+a\n",
         "diff --git a/n.ex b/n.ex\nnew file mode 100755\nindex 0000000..2 \n@@ -0,0 +1 @@\n+a\n"},
        {"diff --git a/d.ex b/d.ex\ndeleted file mode 100644\nindex 1..0000000\n--- a/d.ex\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n",
         "diff --git a/d.ex b/d.ex\ndeleted file mode 100644\nindex 1..0000000\n@@ -1 +0,0 @@\n-a\n"},
        {"diff --git a/old.ex b/new.ex\nsimilarity index 90%\nrename from old.ex\nrename to new.ex\nindex 1..2 100644\n--- a/old.ex\n+++ b/new.ex\n@@ -1 +1 @@\n-a\n+b\n",
         "diff --git a/old.ex b/new.ex\nsimilarity index 90%\nrename from old.ex\nrename to new.ex\nindex 1..2 100644\n@@ -1 +1 @@\n-a\n+b\n"}
      ]

      for {original, expected} <- sections do
        assert Diff.fold_headers(original) == expected
        assert Diff.expand(expected) == {:ok, original}
      end

      # And concatenated, with commit headers in front and a pure rename and
      # a binary notice between: every untouched line stays where it was.
      prefix = "commit 0123abcd\nAuthor: A <a@b.c>\nDate:   Thu Aug 20 2026\n\n    message\n\n"

      between =
        "diff --git a/p.ex b/q.ex\nsimilarity index 100%\nrename from p.ex\nrename to q.ex\n" <>
          "diff --git a/i.png b/i.png\nindex 1..2 100644\nBinary files a/i.png and b/i.png differ\n"

      original = prefix <> Enum.map_join(sections, "", &elem(&1, 0)) <> between

      folded = Diff.fold_headers(original)
      assert folded == prefix <> Enum.map_join(sections, "", &elem(&1, 1)) <> between
      assert Diff.expand(folded) == {:ok, original}
    end

    test "the mode lines survive verbatim: a 100755 new file is not normalised" do
      text =
        "diff --git a/s.sh b/s.sh\nnew file mode 100755\nindex 0000000..1\n--- /dev/null\n+++ b/s.sh\n@@ -0,0 +1 @@\n+#!/bin/sh\n"

      assert Diff.fold_headers(text) =~ "new file mode 100755"
      assert Diff.expand(Diff.fold_headers(text)) == {:ok, text}
    end

    test "a section whose pair disagrees with its header is left whole, and expands to itself" do
      # `--no-prefix` output: no `a/` and `b/` to derive.
      text = "diff --git x.ex x.ex\nindex 1..2 100644\n--- x.ex\n+++ x.ex\n@@ -1 +1 @@\n-a\n+b\n"
      assert Diff.fold_headers(text) == text
      assert Diff.expand(text) == {:ok, text}

      # A pair belonging to different paths than the header names.
      text =
        "diff --git a/x.ex b/x.ex\nindex 1..2 100644\n--- a/y.ex\n+++ b/y.ex\n@@ -1 +1 @@\n-a\n+b\n"

      assert Diff.fold_headers(text) == text
      assert Diff.expand(text) == {:ok, text}
    end

    test "text with no git sections expands to itself" do
      assert Diff.expand("") == {:ok, ""}
      assert Diff.expand("just\nsome\nlines\n") == {:ok, "just\nsome\nlines\n"}
      assert Diff.expand(@realistic) == {:ok, @realistic}
    end
  end

  describe "the ambiguity guard" do
    test "a diff already missing its pair is not folded into one that would grow it back" do
      # Thirteen foldable sections and one that a tool already trimmed: the
      # rendering clears the floor, but expanding it would invent a pair for
      # the trimmed section, so the self-check refuses the whole block.
      trimmed = "diff --git a/t.ex b/t.ex\nindex 1..2 100644\n@@ -1 +1 @@\n-a\n+b\n"
      text = sweep(13) <> trimmed

      folded = Diff.fold_headers(text)
      assert byte_size(folded) <= @floor * byte_size(text)
      refute Diff.expand(folded) == {:ok, text}
      assert Diff.fold(text) == :skip
      assert Diff.shape(text, :string) == :skip
    end

    test "a header with a path containing ` b/` is never split by guesswork" do
      ambiguous =
        "diff --git a/x b/y.ex b/x b/y.ex\nindex 1..2 100644\n--- a/x b/y.ex\n+++ b/x b/y.ex\n@@ -1 +1 @@\n-a\n+b\n"

      assert Diff.fold_headers(ambiguous) == ambiguous
      assert Diff.expand(ambiguous) == {:ok, ambiguous}

      # The same section without its pair cannot be expanded, so it is an
      # error rather than a guess at which ` b/` separates the paths.
      assert Diff.expand("diff --git a/x b/y.ex b/x b/y.ex\nindex 1..2 100644\n@@ -1 +1 @@\n-a\n") ==
               :error

      assert Diff.expand("diff --git a/x\n@@ -1 +1 @@\n-a\n") == :error

      assert Diff.expand(
               ~s(diff --git "a/caf\\303\\251.ex" "b/caf\\303\\251.ex"\n@@ -1 +1 @@\n-a\n)
             ) ==
               :error
    end

    test "a quoted path is left whole" do
      quoted =
        ~s(diff --git "a/caf\\303\\251.ex" "b/caf\\303\\251.ex"\nindex 1..2 100644\n--- "a/caf\\303\\251.ex"\n+++ "b/caf\\303\\251.ex"\n@@ -1 +1 @@\n-a\n+b\n)

      assert Diff.fold_headers(quoted) == quoted
      assert Diff.expand(quoted) == {:ok, quoted}
    end

    test "a CRLF diff is left whole rather than folded into LF lines" do
      text = sweep(14, newline: "\r\n")
      assert byte_size(text) >= 512
      assert Diff.applicable?(text, :string)
      assert Diff.fold_headers(text) == text
      assert Diff.expand(text) == {:ok, text}
      assert Diff.shape(text, :string) == :skip
    end

    test "a hunk line spelled like a header is hunk content, not a section" do
      # A diff of a file that itself contains a diff: the inner header is a
      # removed line, the inner pair are removed lines, and none of it is
      # touched or mistaken for a section boundary.
      inner =
        "-diff --git a/in.ex b/in.ex\n-index 1..2 100644\n---- a/in.ex\n-+++ b/in.ex\n-@@ -1 +1 @@\n"

      text =
        "diff --git a/x.md b/x.md\nindex 1..2 100644\n--- a/x.md\n+++ b/x.md\n@@ -1,5 +1 @@\n" <>
          inner <> "+gone\n"

      folded = Diff.fold_headers(text)

      assert folded ==
               "diff --git a/x.md b/x.md\nindex 1..2 100644\n@@ -1,5 +1 @@\n" <>
                 inner <> "+gone\n"

      assert Diff.expand(folded) == {:ok, text}
    end
  end

  describe "array-form content" do
    test "a single text block is folded in place, other members kept" do
      text = sweep(14)
      block = %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}

      assert Diff.applicable?([block], :array)
      assert {:ok, [shaped]} = Diff.shape([block], :array)
      assert shaped["cache_control"] == %{"type" => "ephemeral"}
      assert shaped["type"] == "text"
      assert Diff.expand(shaped["text"]) == {:ok, text}
    end

    test "several text blocks, an image, or an empty list are declined" do
      text_block = %{"type" => "text", "text" => sweep(14)}
      image = %{"type" => "image", "source" => %{"type" => "base64", "data" => "AA=="}}

      for value <- [[text_block, text_block], [text_block, image], [image], []] do
        refute Diff.applicable?(value, :array)
        assert Diff.shape(value, :array) == :skip
      end
    end

    test "a string is not array-form and a list is not string-form" do
      text = sweep(14)
      refute Diff.applicable?(text, :array)
      refute Diff.applicable?([%{"type" => "text", "text" => text}], :string)
      assert Diff.shape(text, :array) == :skip
      assert Diff.shape([%{"type" => "text", "text" => text}], :string) == :skip
    end
  end

  describe "round trip over generated diffs" do
    # No StreamData here: a seeded generator of multi-file git diffs —
    # modifications, new and deleted files with their modes, pure renames and
    # renames with changes, binary notices and binary patches, mode changes,
    # quoted and ambiguous and unicode paths, commit headers in front, hunks
    # with and without trailing context, `\ No newline at end of file`, hunk
    # lines spelled like headers, and CRLF for some seeds.
    @paths [
      "lib/ixway/shape.ex",
      "test/ixway/shape/families/diff_test.exs",
      "docs/日本語/ノート.md",
      "a.txt",
      "deep/nested/dir with space/file_name.ex",
      "src/main.rs",
      "x b/y.ex",
      "Makefile"
    ]
    @line_texts [
      "",
      "  def call(conn, _opts) do",
      "diff --git a/q b/q",
      "--- a/q",
      "+++ b/q",
      "@@ -1 +1 @@",
      "\tindented\twith\ttabs",
      "日本語 ✓ naïve café",
      "index 1234567..89abcde 100644",
      "new file mode 100644",
      "}"
    ]

    defp rand(state, bound) do
      {value, state} = :rand.uniform_s(bound, state)
      {value - 1, state}
    end

    defp rand_elem(state, list) do
      {index, state} = rand(state, length(list))
      {Enum.at(list, index), state}
    end

    defp gen_hex(state) do
      {n, state} = rand(state, 0xFFFFFFF)
      {n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(7, "0"), state}
    end

    defp gen_hunk_lines(state, prefixes) do
      {count, state} = rand(state, 5)

      {lines, state} =
        Enum.map_reduce(1..(count + 1), state, fn _i, s ->
          {prefix, s} = rand_elem(s, prefixes)
          {text, s} = rand_elem(s, @line_texts)
          {prefix <> text, s}
        end)

      {trailing_context, state} = rand(state, 2)
      {no_newline, state} = rand(state, 5)

      lines =
        cond do
          trailing_context == 1 and " " in prefixes -> lines ++ [" trailing context"]
          no_newline == 0 -> lines ++ ["\\ No newline at end of file"]
          true -> lines
        end

      {lines, state}
    end

    defp gen_hunks(state, prefixes) do
      {count, state} = rand(state, 2)

      Enum.flat_map_reduce(1..(count + 1), state, fn i, s ->
        {start, s} = rand(s, 400)
        {context, s} = rand_elem(s, ["", " defmodule X do", " fn main() {"])
        {lines, s} = gen_hunk_lines(s, prefixes)

        {[
           "@@ -#{start + i},#{length(lines)} +#{start + i},#{length(lines)} @@#{context}" | lines
         ], s}
      end)
    end

    defp gen_file(state) do
      {kind, state} =
        rand_elem(state, [
          :modify,
          :modify,
          :modify,
          :modify,
          :new,
          :deleted,
          :rename,
          :rename_with_changes,
          :binary,
          :binary_patch,
          :mode_change,
          :quoted
        ])

      {path, state} = rand_elem(state, @paths)
      {other, state} = rand_elem(state, @paths)
      {h1, state} = gen_hex(state)
      {h2, state} = gen_hex(state)
      {mode, state} = rand_elem(state, ["100644", "100755"])
      {hunks, state} = gen_hunks(state, [" ", "+", "-"])
      {added, state} = gen_hunks(state, ["+"])
      {removed, state} = gen_hunks(state, ["-"])

      pieces = %{
        path: path,
        other: other,
        h1: h1,
        h2: h2,
        mode: mode,
        hunks: hunks,
        added: added,
        removed: removed
      }

      {section(kind, pieces), state}
    end

    defp section(:modify, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "index #{p.h1}..#{p.h2} #{p.mode}",
        "--- a/#{p.path}",
        "+++ b/#{p.path}" | p.hunks
      ]
    end

    defp section(:new, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "new file mode #{p.mode}",
        "index 0000000..#{p.h2}",
        "--- /dev/null",
        "+++ b/#{p.path}" | p.added
      ]
    end

    defp section(:deleted, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "deleted file mode #{p.mode}",
        "index #{p.h1}..0000000",
        "--- a/#{p.path}",
        "+++ /dev/null" | p.removed
      ]
    end

    defp section(:rename, p) do
      [
        "diff --git a/#{p.path} b/#{p.other}",
        "similarity index 100%",
        "rename from #{p.path}",
        "rename to #{p.other}"
      ]
    end

    defp section(:rename_with_changes, p) do
      [
        "diff --git a/#{p.path} b/#{p.other}",
        "similarity index 87%",
        "rename from #{p.path}",
        "rename to #{p.other}",
        "index #{p.h1}..#{p.h2} #{p.mode}",
        "--- a/#{p.path}",
        "+++ b/#{p.other}" | p.hunks
      ]
    end

    defp section(:binary, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "index #{p.h1}..#{p.h2} #{p.mode}",
        "Binary files a/#{p.path} and b/#{p.path} differ"
      ]
    end

    defp section(:binary_patch, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "index #{p.h1}..#{p.h2} #{p.mode}",
        "GIT binary patch",
        "literal 12",
        "Tc\${NkU}bJBXqYe9g@k",
        "",
        "literal 0",
        "HcmV?d00001",
        ""
      ]
    end

    defp section(:mode_change, p) do
      [
        "diff --git a/#{p.path} b/#{p.path}",
        "old mode 100644",
        "new mode 100755",
        "index #{p.h1}..#{p.h2}",
        "--- a/#{p.path}",
        "+++ b/#{p.path}" | p.hunks
      ]
    end

    # Git quotes a path carrying non-ASCII bytes, octal-escaped, on every
    # header line; the family parses none of it and leaves the section whole.
    defp section(:quoted, p) do
      old = ~s("a/caf\\303\\251/#{p.path}")
      new = ~s("b/caf\\303\\251/#{p.path}")

      [
        "diff --git #{old} #{new}",
        "index #{p.h1}..#{p.h2} #{p.mode}",
        "--- #{old}",
        "+++ #{new}" | p.hunks
      ]
    end

    defp gen_diff(seed) do
      state = :rand.seed_s(:exsss, {seed, 19, 23})
      {file_count, state} = rand(state, 12)
      {commit_header, state} = rand(state, 4)
      {crlf, state} = rand(state, 8)
      {trailing_newline, state} = rand(state, 6)

      {files, _state} =
        Enum.flat_map_reduce(1..(file_count + 1), state, fn _i, s -> gen_file(s) end)

      prefix =
        if commit_header == 0,
          do: [
            "commit #{String.duplicate("a", 40)}",
            "Author: Someone <s@example.com>",
            "Date:   Thu Aug 20 12:00:00 2026 +0000",
            "",
            "    the message, indented like a context line",
            ""
          ],
          else: []

      lines = prefix ++ files
      lines = if trailing_newline == 0, do: lines, else: lines ++ [""]
      text = Enum.join(lines, if(crlf == 0, do: "\r\n", else: "\n"))
      {text, crlf == 0}
    end

    test "fold_headers/1 and expand/1 are inverses, and fold/1 is floored and self-verified, on 300 diffs" do
      shaped =
        for seed <- 1..300, reduce: 0 do
          shaped ->
            {text, crlf?} = gen_diff(seed)
            folded = Diff.fold_headers(text)

            assert Diff.expand(folded) == {:ok, text}, "seed #{seed}"
            assert byte_size(folded) <= byte_size(text), "seed #{seed}"
            if crlf?, do: assert(folded == text, "seed #{seed}: CRLF must not fold")

            case Diff.fold(text) do
              {:ok, ^folded} ->
                assert byte_size(folded) <= @floor * byte_size(text), "seed #{seed}"
                assert Diff.fold(text) == {:ok, folded}, "seed #{seed}"

                if byte_size(text) >= 512 do
                  assert Diff.applicable?(text, :string), "seed #{seed}"
                  assert Diff.shape(text, :string) == {:ok, folded}, "seed #{seed}"
                end

                shaped + 1

              :skip ->
                assert byte_size(folded) > @floor * byte_size(text), "seed #{seed}"
                assert Diff.shape(text, :string) == :skip, "seed #{seed}"
                shaped
            end
        end

      # The property is vacuous if the floor skips everything. The generator
      # keeps hunks small on purpose — a realistic hunk dilutes the header
      # saving below the floor, which is the family's honest finding, not
      # a property worth three hundred seeds.
      assert shaped > 50
    end
  end

  describe "through Ixway.Shape.apply/4" do
    setup do
      previous = Application.get_env(:ixway, Shape)
      # A generous deadline: this proves the family's output rides the
      # pipeline, not that it fits the budget on a loaded test node.
      Application.put_env(:ixway, Shape, families: [Diff], deadline_ms: 5_000)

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
          %{"role" => "user", "content" => "show me the diff"},
          %{
            "role" => "assistant",
            "content" => [%{"type" => "tool_use", "id" => "t1", "name" => "Bash", "input" => %{}}]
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

    test "a realistic diff forwards the client's own bytes: the fold cannot clear the floor" do
      raw = body(@realistic)

      result = Shape.apply(raw, :messages, %{id: "diff-apply", source: "client_header"}, nil)

      assert result.arm == :shape
      assert result.outcome == :unchanged
      assert result.body == raw
      assert result.blocks == []
    end

    test "a many-small-files diff is shaped in both wire forms; every other byte is the client's" do
      text = sweep(14)
      raw = body(text)

      result = Shape.apply(raw, :messages, %{id: "diff-apply", source: "client_header"}, nil)

      assert result.outcome == :shaped
      assert result.candidates == 3
      assert byte_size(result.body) < byte_size(raw)

      assert [
               %{message_index: 2, block_index: 0, kind: :string, family: :diff} = first,
               %{message_index: 2, block_index: 2, kind: :array, family: :diff} = third
             ] = result.blocks

      assert first.bytes_after < first.bytes_before
      assert third.bytes_after < third.bytes_before

      forwarded = Jason.decode!(result.body)
      [string_block, short_block, array_block] = Enum.at(forwarded["messages"], 2)["content"]

      assert Diff.expand(string_block["content"]) == {:ok, text}
      assert short_block["content"] == "short"
      assert [%{"type" => "text", "text" => folded}] = array_block["content"]
      assert Diff.expand(folded) == {:ok, text}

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
  end
end
