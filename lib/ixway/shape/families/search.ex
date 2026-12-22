defmodule Ixway.Shape.Families.Search do
  @moduledoc """
  Lossless search-output folding — grep and ripgrep's `path:line:text` rows
  regrouped into ripgrep's `--heading` form.

  A tool result that is search output (Claude Code's Grep tool, a `grep -rn`
  or `rg -n` run through Bash) states the path on every row. Consecutive rows
  sharing a path are folded under the path once, on its own line, with the
  path elided from each row beneath it:

      lib/ixway/shape.ex:143:  def apply(raw_body, kind, session, policy) do
      lib/ixway/shape.ex:158:  defp shape(raw_body) do
      lib/ixway/shape/cache.ex:12:  def get(key) do

  becomes

      lib/ixway/shape.ex
      143:  def apply(raw_body, kind, session, policy) do
      158:  defp shape(raw_body) do
      lib/ixway/shape/cache.ex
      12:  def get(key) do

  which is what ripgrep prints to a terminal by default, so a model reads it
  without an expander. Nothing is dropped and nothing is reordered: a path
  that recurs later is headed again where it recurs, and every line that is
  not a match row — ripgrep's `--` between context groups, its `path-line-`
  context lines, `Binary file … matches`, blank lines — is kept verbatim and
  ends the current group.

  The representation and the fold are Headroom's `search_heading` /
  `search_unheading` (`headroom/transforms/lossless_compaction.py`,
  Apache-2.0; see `NOTICE`), as are the 512-byte and 15% floors. What is
  ours is the grammar below, which Headroom leaves to its round-trip check:
  its inverse takes *any* non-row line followed by a row as a header, so a
  timestamp or a stray `12:foo` in the input silently becomes a data row.
  Here those inputs are refused up front, and the round trip is verified on
  top of that rather than instead of it.

  ## The grammar, and why it is unambiguous

  A **match row** in the input is `path:row`, split at the **first** colon,
  where `path` is what `Ixway.Observe.WouldCompress.family/1` counts as a
  path — non-empty, no space or tab, containing a `/` or a `.` — and `row`
  is one or more ASCII digits followed by a colon and anything at all. So a
  path never contains a colon; `file.ex:12` inside the match text sits in
  the row's tail and is re-prefixed exactly; and a Windows-style
  `C:\\src\\a.ex:12:…` is not a match row (its first field is `C`) and
  passes through verbatim. The column of `path:line:col:text` output is
  simply part of the row — the fold never parses it.

  In the folded text a **row** is any line starting with digits and a colon;
  a **header** is a line with no colon that is path-like and is immediately
  followed by a row; everything else is a verbatim line. `expand/1` emits
  `header:row` for every row under the active header, clears the header at
  the first non-row line, and returns `:error` for a row with no header
  active — a fold never produces one.

  Two facts make the inverse exact. A header always has at least one row
  under it, so a verbatim line is never mistaken for one; and the fold
  **refuses** any input whose non-match lines include a row-shaped line
  (`12:foo`, a `10:15:30` timestamp, text already in heading form), because
  that line would read back as a row. Carriage returns stay on the row
  they ended — a header is never given one — and a trailing newline is a
  trailing empty line, so CRLF and unterminated output both round-trip
  byte for byte.

  `fold/1` does not take that reasoning on faith: it runs `expand/1` over its
  own output and returns `:skip` unless `expand(fold(text)) == {:ok, text}`
  on *this* input. A fold that cannot prove itself lossless on a block is not
  applied to that block.

  ## Floors, and agreement with the estimator

  `applicable?/2` is the estimator's verdict: at least 512 bytes and
  `WouldCompress.family/1 == :search` (a majority of non-blank lines are
  match rows). `fold/1` then asks for at least 15% saved, so the projected
  saving beside the operator's toggle and the saving this family delivers
  describe one thing. A run with one match per file is byte-neutral under
  this fold (`path\\nrow` is as long as `path:row`) and is skipped; the
  saving is in files with several matches, which is what a content-mode
  search over a codebase produces.

  ## Wire forms

  String-form content is the tool's text. Array-form content applies when
  the list is a single text block — the shape Claude Code sends — and that
  block's text is folded in place with its other members kept; any other
  array is declined.
  """

  @behaviour Ixway.Shape.Family

  alias Ixway.Shape

  @min_bytes 512
  @min_saving 0.15

  @impl true
  def family, do: :search

  # The classifier verdict this family folds. `Ixway.Shape` classifies a
  # block once and offers it only to the family that claims the answer, so
  # `applicable?/2` below must never be true for a text the classifier calls
  # something else — `Ixway.Shape.FamilyClaimTest` holds that line.
  @impl true
  def detects, do: :search

  # Measured cold cost per byte of block content (:search):
  # one memoized classification, then the heading fold and its self-verify:
  # measured 81-91 ns/byte over 26KB-266KB.
  @impl true
  def cost_per_byte_ns, do: 100

  @impl true
  def applicable?(text, :string) when is_binary(text), do: candidate?(text)

  def applicable?([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: candidate?(text)

  def applicable?(_value, _kind), do: false

  @impl true
  def shape(text, :string) when is_binary(text), do: fold_text(text)

  def shape([%{"type" => "text", "text" => text} = block], :array) when is_binary(text) do
    with {:ok, folded} <- fold_text(text), do: {:ok, [Map.put(block, "text", folded)]}
  end

  def shape(_value, _kind), do: :skip

  defp candidate?(text) do
    byte_size(text) >= @min_bytes and Shape.detection(text) == :search
  end

  defp fold_text(text), do: if(candidate?(text), do: fold(text), else: :skip)

  @doc """
  The fold: the heading form, if it is worth applying and provably lossless
  on this text, else `:skip`.

  Worth applying means at least 15% smaller. `:skip` also covers an input
  the grammar refuses — a non-match line that would read back as a row —
  and, should the refusal ever miss one, an output `expand/1` does not take
  back to the input. The byte floor is the caller's: the family applies it
  to the text, the estimator to the recorded block.
  """
  @spec fold(text :: binary()) :: {:ok, binary()} | :skip
  def fold(text) when is_binary(text) do
    with {:ok, folded} <- render(String.split(text, "\n"), nil, []),
         true <- byte_size(folded) <= (1 - @min_saving) * byte_size(text),
         {:ok, ^text} <- expand(folded) do
      {:ok, folded}
    else
      _skip -> :skip
    end
  end

  @doc """
  The inverse of `fold/1`: the original text, or `:error` when the text
  carries a row with no header active, which a fold never produces.

  Text with no headers at all is its own expansion.
  """
  @spec expand(folded :: binary()) :: {:ok, binary()} | :error
  def expand(folded) when is_binary(folded) do
    case unfold(String.split(folded, "\n"), []) do
      {:ok, lines} -> {:ok, join(lines)}
      :error -> :error
    end
  end

  ## The fold

  defp render([], _path, acc), do: {:ok, join(acc)}

  defp render([line | rest], path, acc) do
    case match_row(line) do
      {^path, row} -> render(rest, path, [row | acc])
      {new_path, row} -> render(rest, new_path, [row, new_path | acc])
      :other -> if row?(line), do: :ambiguous, else: render(rest, nil, [line | acc])
    end
  end

  # `path:row` at the first colon, with a path-like path and a row-shaped
  # remainder. The row keeps everything after that colon — line, column if
  # any, text — as one sub-binary, so nothing is rebuilt on the way back.
  defp match_row(line) do
    case :binary.split(line, ":") do
      [path, row] -> if path_like?(path) and row?(row), do: {path, row}, else: :other
      [_line] -> :other
    end
  end

  ## The inverse

  defp unfold([], acc), do: {:ok, acc}

  defp unfold([line | rest], acc) do
    cond do
      row?(line) -> :error
      header?(line) and next_row?(rest) -> under(line, rest, acc)
      true -> unfold(rest, [line | acc])
    end
  end

  defp under(path, [line | rest], acc) do
    if row?(line),
      do: under(path, rest, [[path, ?:, line] | acc]),
      else: unfold([line | rest], acc)
  end

  defp under(_path, [], acc), do: {:ok, acc}

  defp next_row?([next | _rest]), do: row?(next)
  defp next_row?([]), do: false

  defp header?(line), do: not String.contains?(line, ":") and path_like?(line)

  ## The vocabulary

  # The estimator's notion of a path (`WouldCompress.search_line?/1`), kept
  # in step by hand: a separator or an extension, no whitespace, so a
  # `10:15:30` timestamp does not read as a file called `10`.
  defp path_like?(path) do
    path != "" and not String.contains?(path, [" ", "\t"]) and String.contains?(path, ["/", "."])
  end

  # One or more ASCII digits, then a colon. Digits only — `Integer.parse/1`
  # would take `+12` and `1_000`, and a row the inverse cannot recognise as
  # one is a row that does not come back.
  defp row?(<<digit, rest::binary>>) when digit in ?0..?9, do: row_tail(rest)
  defp row?(_line), do: false

  defp row_tail(<<digit, rest::binary>>) when digit in ?0..?9, do: row_tail(rest)
  defp row_tail(<<?:, _rest::binary>>), do: true
  defp row_tail(_rest), do: false

  # Lines are accumulated in reverse as iodata; one pass back to a binary.
  defp join(reversed_lines) do
    reversed_lines |> Enum.reverse() |> Enum.intersperse(?\n) |> IO.iodata_to_binary()
  end
end
