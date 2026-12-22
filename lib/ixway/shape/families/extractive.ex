defmodule Ixway.Shape.Families.Extractive do
  @moduledoc """
  Extractive text — the first lossy family.

  A `:text` tool result that clears the floors keeps its most salient lines
  and its first and last few, loses the rest to `[... N lines elided ...]`
  notices, and ends with a marker the model can redeem through
  `ixway_retrieve` for the exact bytes that were dropped. The would-compress
  estimate found 97% of the eligible bytes in agent traffic sit in
  `text`/`json_object` blocks the lossless families cannot touch; this is the
  family that reaches them.

  ## What it takes from Headroom, and what it leaves

  The selection is Headroom's TextCrusher (`crates/headroom-core/src/
  transforms/text_crusher/`, Apache-2.0 — see NOTICE): lines as segments;
  a score of salience and recency, short lines at a quarter weight; the
  budget as a fraction of the bytes; 3-shingle near-duplicate suppression
  at 0.85. Its salience predicate is theirs verbatim — a digit, one of ten
  keywords, an all-caps identifier, a dotted name — plus a path separator,
  which agent output is full of. Two things are deliberately not ported:
  the BM25 **query-relevance** term (the heaviest weight in their formula)
  and the ML fallback. Both make the output depend on the conversation,
  and a lossy replacement that varies with context is a prompt-cache miss
  ixway caused — shaping makes a fold a pure function of the block's
  bytes. With relevance gone, salience is rebalanced to carry the content
  signal on its own (3.0 against recency's 0.5, from 1.5 and 1.0).

  ## The harness wrapper

  Claude Code appends `<system-reminder>` segments to tool results.
  `Ixway.Shape.Wrapper.split/1` takes them off both ends; the fold sees the
  target between, and the wrapper goes upstream verbatim. The stored
  original is the target, so the marker redeems to exactly what was
  replaced.

  ## Floors and protections

  The target is at least #{1024} bytes and #{12} lines. A block that
  already carries a marker is never folded again (double compression would
  launder the only handle on real bytes), and a small block dense with
  error keywords — a tool error the model needs whole — is left alone
  (Headroom's protection rule: ≤ 8,000 bytes with two or more distinct
  keywords). `applicable?/2` holds to the classifier's `:text` verdict, so
  log, search and diff output stay with their lossless families.
  """

  @behaviour Ixway.Shape.Family

  alias Ixway.Shape.{Marker, Wrapper}

  @min_bytes 1024
  @min_lines 12
  @anchor 3
  @target_ratio 0.5
  @w_salience 3.0
  @w_recency 0.5
  @short_chars 12
  @short_penalty 0.25
  @near_dup 0.85
  @shingle 3
  @keywords ~w(error exception failed failure fail warning traceback assert todo fixme)
  @punctuation ".,;:!?\"'()[]{}<>`*_-"
  # Headroom's twelve error keywords, and the size under which a block
  # dense with them is a tool error to be kept whole.
  @error_keywords ~w(error exception failed failure critical fatal crash panic abort timeout denied rejected)
  @error_max_bytes 8_000
  @error_min_keywords 2

  @impl true
  def family, do: :extractive_text

  @impl true
  def detects, do: :text

  @impl true
  def lossy?, do: true

  # Measured cold cost per byte of block content, `applicable?/2` plus
  # `shape/2` with the classification uncached: 180-300 ns/byte over
  # 22KB-112KB of prose (the byte-level `salient?/1` is what brought it
  # down from 1,270). Declared at the top of that range. At the default
  # deadline the ceiling is ~22KB; `deadline_ms` is the operator's lever.
  @impl true
  def cost_per_byte_ns, do: 300

  @impl true
  def applicable?(text, :string) when is_binary(text), do: candidate?(text)

  def applicable?([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: candidate?(text)

  def applicable?(_value, _kind), do: false

  @impl true
  def shape(text, :string) when is_binary(text), do: fold_text(text)

  def shape([%{"type" => "text", "text" => text} = block], :array) when is_binary(text) do
    with {:ok, folded, originals} <- fold_text(text),
         do: {:ok, [Map.put(block, "text", folded)], originals}
  end

  def shape(_value, _kind), do: :skip

  defp candidate?(text) do
    {_leading, target, _trailing} = Wrapper.split(text)

    byte_size(target) >= @min_bytes and not Marker.marked?(text) and
      Ixway.Shape.detection(text) == :text and
      length(lines(target)) >= @min_lines and not tool_error?(target)
  end

  defp fold_text(text) do
    {leading, target, trailing} = Wrapper.split(text)

    with true <- candidate?(text),
         {:ok, folded} <- extract(target) do
      {:ok, leading <> folded <> trailing, [{Marker.id(target), target}]}
    else
      _declined -> :skip
    end
  end

  @doc """
  The fold over a bare target: kept lines in original order, each dropped
  run as one notice, and the marker notice last — or `:skip` when nothing
  would be dropped or the result is not smaller. Pure in `target`.
  """
  @spec extract(target :: binary()) :: {:ok, binary()} | :skip
  def extract(target) when is_binary(target) do
    lines = lines(target)
    n = length(lines)
    kept = keep_set(lines, n, byte_size(target))

    if MapSet.size(kept) == n do
      :skip
    else
      folded = render(lines, kept, n, Marker.id(target))
      if byte_size(folded) < byte_size(target), do: {:ok, folded}, else: :skip
    end
  end

  defp lines(target), do: String.split(target, "\n")

  # The keep set: the anchors, then lines in score order until the byte
  # budget is spent, skipping near-duplicates of what is already kept.
  defp keep_set(lines, n, total_bytes) do
    indexed = Enum.with_index(lines)
    words = Map.new(indexed, fn {line, i} -> {i, split_words(line)} end)
    sizes = Map.new(indexed, fn {line, i} -> {i, byte_size(line)} end)
    budget = @target_ratio * total_bytes

    anchors =
      Enum.concat(0..min(@anchor - 1, n - 1), max(n - @anchor, 0)..(n - 1))
      |> MapSet.new()

    seen =
      Enum.reduce(anchors, MapSet.new(), fn i, seen ->
        MapSet.union(seen, shingles(Map.fetch!(words, i)))
      end)

    spent = anchors |> Enum.map(&Map.fetch!(sizes, &1)) |> Enum.sum()

    order =
      indexed
      |> Enum.reject(fn {_line, i} -> MapSet.member?(anchors, i) end)
      |> Enum.map(fn {line, i} -> {score(line, Map.fetch!(words, i), i, n), i} end)
      |> Enum.sort_by(fn {score, i} -> {-score, i} end)

    order
    |> Enum.reduce_while({anchors, seen, spent}, fn {_score, i}, {kept, seen, spent} ->
      if spent >= budget,
        do: {:halt, {kept, seen, spent}},
        else:
          {:cont,
           consider(i, shingles(Map.fetch!(words, i)), Map.fetch!(sizes, i), kept, seen, spent)}
    end)
    |> elem(0)
  end

  # One candidate line: kept unless it is a near-duplicate of what is kept.
  defp consider(i, line_shingles, size, kept, seen, spent) do
    if near_duplicate?(line_shingles, seen),
      do: {kept, seen, spent},
      else: {MapSet.put(kept, i), MapSet.union(seen, line_shingles), spent + size}
  end

  defp score(line, words, i, n) do
    recency = (i + 1) / n
    salience = Enum.count(words, &salient?/1) / (length(words) + 1)
    base = @w_salience * salience + @w_recency * recency
    if byte_size(line) < @short_chars, do: base * @short_penalty, else: base
  end

  @doc """
  Headroom's salience predicate, as one pass over the word's bytes: a
  digit, a path separator, a dot with a name on both sides, an all-caps
  identifier of two or more letters, or one of the ten keywords once the
  punctuation around it is stripped. Byte-level on purpose — the regex
  form measured 900ns per byte of block, most of the fold's whole cost;
  non-ASCII letters count as letters that are not upper case.
  """
  @spec salient?(word :: String.t()) :: boolean()
  def salient?(word) when is_binary(word), do: scan(word, word, 0, 0, false)

  # Walks the word: `prev` is the byte before, `alpha` the letters seen so
  # far, `lower?` whether any of them was not upper case.
  defp scan(<<c, _::binary>>, _word, _prev, _alpha, _lower?) when c in ?0..?9 or c == ?/, do: true

  defp scan(<<?., next, _::binary>>, _word, prev, _alpha, _lower?)
       when prev != 0 and (prev in ?a..?z or prev in ?A..?Z or prev in ?0..?9 or prev == ?_) and
              (next in ?a..?z or next in ?A..?Z or next in ?0..?9 or next == ?_),
       do: true

  defp scan(<<c, rest::binary>>, word, _prev, alpha, lower?) when c in ?A..?Z,
    do: scan(rest, word, c, alpha + 1, lower?)

  defp scan(<<c, rest::binary>>, word, _prev, alpha, _lower?) when c in ?a..?z or c >= 128,
    do: scan(rest, word, c, alpha + 1, true)

  defp scan(<<c, rest::binary>>, word, _prev, alpha, lower?),
    do: scan(rest, word, c, alpha, lower?)

  defp scan(<<>>, _word, _prev, alpha, false) when alpha >= 2, do: true
  defp scan(<<>>, word, _prev, alpha, _lower?), do: alpha in 4..9 and keyword?(word)

  # Only reached for a word whose letter count fits a keyword.
  defp keyword?(word) do
    word
    |> String.trim(@punctuation)
    |> String.downcase()
    |> Kernel.in(@keywords)
  end

  # Whitespace-split on bytes: `String.split/1` is Unicode-aware and
  # measured 85ns per byte of block on its own.
  defp split_words(line), do: :binary.split(line, [" ", "\t", "\r"], [:global, :trim_all])

  defp shingles(words) when length(words) < @shingle, do: MapSet.new()

  defp shingles(words) do
    words
    |> Enum.map(&String.downcase/1)
    |> Enum.chunk_every(@shingle, 1, :discard)
    |> MapSet.new()
  end

  defp near_duplicate?(line_shingles, seen) do
    size = MapSet.size(line_shingles)

    size > 0 and
      MapSet.size(MapSet.intersection(line_shingles, seen)) / size >= @near_dup
  end

  @doc false
  # Kept lines in order; each maximal dropped run becomes one notice; the
  # marker notice closes the block. Shared with `Sampling` for text.
  @spec render([String.t()], MapSet.t(non_neg_integer()), non_neg_integer(), Marker.id()) ::
          String.t()
  def render(lines, kept, n, marker) do
    {out, pending} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {line, i}, {out, dropped} ->
        if MapSet.member?(kept, i),
          do: {[line | flush(out, dropped)], 0},
          else: {out, dropped + 1}
      end)

    body = out |> flush(pending) |> Enum.reverse() |> Enum.join("\n")
    body <> "\n" <> Marker.notice(MapSet.size(kept), n, "lines", marker)
  end

  defp flush(out, 0), do: out
  defp flush(out, dropped), do: ["[... #{dropped} lines elided ...]" | out]

  # Headroom's protection rule: a tool error the model needs whole.
  defp tool_error?(target) do
    byte_size(target) <= @error_max_bytes and
      target
      |> String.downcase()
      |> then(fn lower -> Enum.count(@error_keywords, &String.contains?(lower, &1)) end) >=
        @error_min_keywords
  end
end
