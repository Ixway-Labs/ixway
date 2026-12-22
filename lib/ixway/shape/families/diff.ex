defmodule Ixway.Shape.Families.Diff do
  @moduledoc """
  Lossless header folding over unified diffs — the `:diff` family, measured
  instead of assumed.

  The would-compress estimate reported `:diff` at an assumed 0.6 bytes kept,
  Headroom's `DiffCompressor` figure. That compressor is **lossy**: it scores hunks,
  keeps twenty files and ten hunks per file, trims context to two lines
  either side, rewrites every `new file mode` to `100644` and drops the
  `index` lines. None of that is portable under the rule that shaping v1
  is lossless folds only, so nothing of its algorithm is here. What this
  module takes from Headroom (`crates/headroom-core/src/transforms/
  diff_compressor.rs`, Apache-2.0 — see NOTICE) is its recognition grammar
  for the file-header lines — `diff --git a/X b/Y`, `--- a/X` or
  `--- /dev/null`, `+++ b/Y` or `+++ /dev/null` — and its two floors,
  512 bytes and a 15% saving.

  ## The fold

  Git prints four header lines per file, and two of them say nothing the
  first does not:

      diff --git a/lib/foo.ex b/lib/foo.ex
      index 3f2a1b0..9c8d7e6 100644
      --- a/lib/foo.ex
      +++ b/lib/foo.ex
      @@ -10,7 +10,7 @@ defmodule Foo do

  The `---` and `+++` lines are a function of the `diff --git` line and the
  mode lines between them: `a/X` and `b/Y` from the header, `/dev/null` on
  the old side under `new file mode` and on the new side under
  `deleted file mode`. `fold_headers/1` drops exactly that pair, and only
  where the pair is followed by a hunk and equals what the header derives.
  The `index` hashes, mode lines, rename and similarity lines, binary
  notices, every hunk header, every context line, `\\ No newline at end of
  file`, commit headers before the first file, and anything this module does
  not recognise all pass through verbatim. The output is still a git diff —
  a model reads it without the expander — minus the lines it could infer.

  ## Why it is lossless, and why that is checked rather than assumed

  `expand/1` walks the same sections and reinserts the derived pair where a
  section reaches its first hunk without one; a header it cannot parse at
  that point — quoted paths, or a path containing ` b/` so the split is
  ambiguous — is `:error`, never a guess. `fold/1` does not take the pair on
  faith: it runs `expand/1` over its own output and reports `{:ok, folded}`
  only when `expand(fold_headers(text)) == {:ok, text}` byte for byte on
  *this* input. A diff that already lacks its `---`/`+++` lines, a CRLF
  diff whose `\\r` makes the derived lines disagree with the real ones, and
  a mix of folded and unfolded sections all fail that check and are left
  alone. Deterministic by construction: no clock, no state, the bytes in.

  ## Floors, and the honest number

  The same floors as `Ixway.Observe.WouldCompress` and the compaction
  family: at least 512 bytes, detection agreeing with the estimator's
  `family/1`, and a rendering at least 15% smaller, else `:skip`. A unified
  diff is already dense, and the fold saves `14 + 2 × path length` bytes per
  file — a few percent of a typical single-file change, nothing of a diff
  dominated by added lines. It clears the floor only on the many-small-files
  shape: a rename sweep, a version bump, a dozen one-line edits. Most
  realistic diffs settle as `:skip`, and that is the measured figure the
  estimator's assumed 0.6 gives way to.

  ## Wire forms

  As the compaction family: string-form content is the tool's text; array-
  form content applies to a single text block, folded in place with its
  other members kept, and any other array is declined.
  """

  @behaviour Ixway.Shape.Family

  alias Ixway.Shape

  @min_bytes 512
  @min_saving 0.15

  # Git's extended header lines, which sit between `diff --git` and the
  # `---`/`+++` pair and are kept verbatim; two of them decide the pair.
  @extended_header_prefixes [
    "index ",
    "old mode ",
    "new mode ",
    "new file mode ",
    "deleted file mode ",
    "similarity index ",
    "dissimilarity index ",
    "rename from ",
    "rename to ",
    "copy from ",
    "copy to "
  ]

  @typep section :: %{paths: {binary(), binary()} | :error, mode: :modify | :new | :deleted}
  @typep state :: :body | {:header, section()}

  @impl true
  def family, do: :diff

  # The classifier verdict this family folds. `Ixway.Shape` classifies a
  # block once and offers it only to the family that claims the answer, so
  # `applicable?/2` below must never be true for a text the classifier calls
  # something else — `Ixway.Shape.FamilyClaimTest` holds that line.
  @impl true
  def detects, do: :diff

  # Measured cold cost per byte of block content (:diff):
  # the cheapest fold that ships — the header pair is dropped and the hunks
  # are carried verbatim: measured 46-72 ns/byte over 6KB-63KB.
  @impl true
  def cost_per_byte_ns, do: 80

  @impl true
  def applicable?(text, :string) when is_binary(text), do: candidate?(text)

  def applicable?([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: candidate?(text)

  def applicable?(_value, _kind), do: false

  @impl true
  def shape(text, :string) when is_binary(text), do: shape_text(text)

  def shape([%{"type" => "text", "text" => text} = block], :array) when is_binary(text) do
    with {:ok, folded} <- shape_text(text), do: {:ok, [Map.put(block, "text", folded)]}
  end

  def shape(_value, _kind), do: :skip

  defp candidate?(text), do: byte_size(text) >= @min_bytes and Shape.detection(text) == :diff

  defp shape_text(text), do: if(candidate?(text), do: fold(text), else: :skip)

  @doc """
  The fold, if it is worth applying and provably lossless on this text,
  else `:skip`.

  Worth applying means at least 15% smaller; provably lossless means
  `expand/1` over the folded text reproduces `text` byte for byte. The byte
  floor and detection are the caller's (`applicable?/2`), as for the
  compaction family.
  """
  @spec fold(text :: binary()) :: {:ok, binary()} | :skip
  def fold(text) when is_binary(text) do
    folded = fold_headers(text)

    with true <- byte_size(folded) <= (1 - @min_saving) * byte_size(text),
         {:ok, ^text} <- expand(folded) do
      {:ok, folded}
    else
      _skip -> :skip
    end
  end

  @doc """
  The rendering: `text` with every derivable `---`/`+++` pair removed, and
  nothing else changed. Applies no floor and no verification — `fold/1`
  does — and returns the text unchanged when no section has a derivable
  pair.
  """
  @spec fold_headers(text :: binary()) :: binary()
  def fold_headers(text) when is_binary(text) do
    text |> String.split("\n") |> fold_lines(:body, []) |> finish()
  end

  @doc """
  The inverse of `fold_headers/1`: the derived `---`/`+++` pair reinserted
  before the first hunk of every section that lacks one. `:error` when such
  a section's `diff --git` line cannot be split into exactly one `a/` and
  one `b/` path.
  """
  @spec expand(folded :: binary()) :: {:ok, binary()} | :error
  def expand(folded) when is_binary(folded) do
    case folded |> String.split("\n") |> expand_lines(:body, []) do
      {:ok, acc} -> {:ok, finish(acc)}
      :error -> :error
    end
  end

  defp finish(acc), do: acc |> Enum.reverse() |> Enum.join("\n")

  ## The fold walk

  @spec fold_lines([binary()], state(), [binary()]) :: [binary()]
  defp fold_lines([], _state, acc), do: acc

  defp fold_lines(["diff --git " <> _ = line | rest], _state, acc),
    do: fold_lines(rest, {:header, section(line)}, [line | acc])

  defp fold_lines(
         ["--- " <> _ = minus, "+++ " <> _ = plus, "@@" <> _ = hunk | rest],
         {:header, section} = state,
         acc
       ) do
    if file_lines(section) == {:ok, {minus, plus}},
      do: fold_lines([hunk | rest], state, acc),
      else: fold_lines([plus, hunk | rest], :body, [minus | acc])
  end

  defp fold_lines([line | rest], {:header, section}, acc) do
    if extended_header?(line),
      do: fold_lines(rest, {:header, note(section, line)}, [line | acc]),
      else: fold_lines(rest, :body, [line | acc])
  end

  defp fold_lines([line | rest], :body, acc), do: fold_lines(rest, :body, [line | acc])

  ## The expand walk

  @spec expand_lines([binary()], state(), [binary()]) :: {:ok, [binary()]} | :error
  defp expand_lines([], _state, acc), do: {:ok, acc}

  defp expand_lines(["diff --git " <> _ = line | rest], _state, acc),
    do: expand_lines(rest, {:header, section(line)}, [line | acc])

  defp expand_lines(["@@" <> _ = hunk | rest], {:header, section}, acc) do
    case file_lines(section) do
      {:ok, {minus, plus}} -> expand_lines(rest, :body, [hunk, plus, minus | acc])
      :error -> :error
    end
  end

  defp expand_lines([line | rest], {:header, section}, acc) do
    if extended_header?(line),
      do: expand_lines(rest, {:header, note(section, line)}, [line | acc]),
      else: expand_lines(rest, :body, [line | acc])
  end

  defp expand_lines([line | rest], :body, acc), do: expand_lines(rest, :body, [line | acc])

  ## Sections

  # The two paths of a `diff --git a/X b/Y` line, split on the one ` b/`
  # between them. A path containing ` b/` splits more than once, and git
  # quotes a path with control or non-ASCII characters (`"a/..."`), which
  # does not start with `a/`; both are `:error`, so neither side ever
  # guesses.
  defp section("diff --git a/" <> rest) do
    case :binary.split(rest, " b/", [:global]) do
      [old, new] when old != "" and new != "" -> %{paths: {old, new}, mode: :modify}
      _other -> %{paths: :error, mode: :modify}
    end
  end

  defp section(_line), do: %{paths: :error, mode: :modify}

  defp note(section, "new file mode " <> _), do: %{section | mode: :new}
  defp note(section, "deleted file mode " <> _), do: %{section | mode: :deleted}
  defp note(section, _line), do: section

  defp extended_header?(line), do: String.starts_with?(line, @extended_header_prefixes)

  defp file_lines(%{paths: :error}), do: :error

  defp file_lines(%{paths: {old, new}, mode: :modify}),
    do: {:ok, {"--- a/" <> old, "+++ b/" <> new}}

  defp file_lines(%{paths: {_old, new}, mode: :new}),
    do: {:ok, {"--- /dev/null", "+++ b/" <> new}}

  defp file_lines(%{paths: {old, _new}, mode: :deleted}),
    do: {:ok, {"--- a/" <> old, "+++ /dev/null"}}
end
