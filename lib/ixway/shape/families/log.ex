defmodule Ixway.Shape.Families.Log do
  @moduledoc """
  Lossless log folding — the second shaping family, and the first to put a
  measured number where `Ixway.Observe.WouldCompress` carried an assumed one.

  The estimator's `:log` ratio of 0.5 is Headroom's `LogCompressor`'s
  figure, and that compressor is **lossy**: it scores lines by level, keeps
  errors with three lines of context either side, and drops the rest behind
  a `[N lines omitted]` summary. Shaping v1 is lossless-only, so
  this family folds nothing but *redundancy* — what the text states twice —
  and `expand/1` reproduces the original byte for byte. The saving is smaller
  than 0.5 and that is the point: it is a number this module observed.

  ## The two folds

  **Run-length.** A block of one to #{8} consecutive lines that repeats
  verbatim is stated once with a trailing count: `GET /health 200 ⟨×40⟩` for
  a single line, `    return f(n - 1) ⟨2 lines ×31⟩` on the last line of a
  repeated two-line block — the shape a Python recursion traceback has. The
  block is the marker's line and the lines before it; the shortest period
  that saves bytes wins, so six identical lines are `⟨×6⟩` and never part of
  a longer block. Headroom's `[... N frames collapsed]` is the lossy cousin:
  it drops *distinct* runtime frames; this family folds only identical ones.

  **Shared ends.** A line that opens or closes with the same bytes as the
  line above it states them by reference: `⟨=K⟩` at the head is "the first K
  bytes of the previous line", `⟨S=⟩` at the tail is "its last S bytes" (a
  line's trailing carriage return, if it has one, is outside both). A
  timestamped health check beneath another becomes `⟨=17⟩01.137Z⟨72=⟩` — a
  column of timestamps under one full line — and a JVM frame in the same
  package as the frame above opens with `⟨=46⟩`. K and S are byte-exact but
  never cut inside a UTF-8 character or a run of letters and digits, so a
  reference never splits a stamp or an identifier and the folded text stays
  valid for the JSON encoder. Lines that share only their middle — a logger
  name between a changing stamp and a changing message — fold nothing; a
  mid-line reference is not a thing a reader follows.

  The run-length pass goes first and the shared-ends pass works on its
  output; a reference always means the last line *expanded*, so the two
  compose without either knowing about the other. Neither fold is applied
  where it would not save bytes — a blank line repeated three times is left
  alone — which is what keeps the output deterministic *and* monotone.

  ## Why the grammar is unambiguous

  The markers use `⟨` (U+27E8) and `⟩` (U+27E9), and `fold/1` **refuses any
  text containing either**. There is no escaping and nothing to get wrong:
  in a folded text every angle bracket belongs to a marker, and `expand/1`
  is strict about it — a bracket that is not a well-formed marker in a valid
  position (`⟨=K⟩` anywhere but the head, `⟨×N⟩` with N < 2, a reference
  longer than the line above, a block longer than what precedes it) is
  `:error`, never a guess. A tool result that happens to carry these
  characters is simply not a candidate, and a text that merely looks folded
  is never expanded by anything on the request path: the gateway only ever
  folds, and only folds what holds no bracket.

  `expand/1` trusts its input's counts to be its own folder's — a
  hand-written `⟨×1000000000⟩` would ask it to build that many lines. It
  runs on the folder's own output, for verification, and nowhere else.

  ## Self-verification and floors

  `shape/2` does not take losslessness on faith. `fold/1` runs `expand/1`
  over its own output and applies the fold only when the result is the
  input, byte for byte; a fold that cannot prove itself on a block is
  `:skip` for that block. The floors are the estimator's, so the projected
  saving beside the operator's toggle and the delivered one describe one
  thing: at least 512 bytes, detected as `:log` by
  `Ixway.Observe.WouldCompress.family/1` (a majority of non-blank lines
  carrying a level token, a stack frame, a `panic:`, or a leading ISO-8601
  timestamp — the same sniff, called rather than copied), and a folded text
  at least 15% smaller. Above those, `Ixway.Shape`'s inflation guard is the
  last word.

  ## Wire forms

  String-form content (`kind: :string`) is the tool's text itself. Array-form
  content applies when the list is a single text block — the shape Claude
  Code sends — and that block's text is folded in place with its other
  members kept. Anything else is declined, as `Compaction` declines it.
  """

  @behaviour Ixway.Shape.Family

  import Bitwise, only: [band: 2]

  alias Ixway.Shape

  @min_bytes 512
  @min_saving 0.15
  @max_period 8
  # A reference costs `⟨=KK⟩` — nine bytes for a two-digit count — so a
  # shorter shared run is not worth its marker, and sixteen bytes is the
  # shortest a reader recognizes as "the same stamp as above".
  @min_shared 16

  @open "⟨"
  @close "⟩"
  @times "×"
  @brackets [@open, @close]

  @impl true
  def family, do: :log

  # The classifier verdict this family folds. `Ixway.Shape` classifies a
  # block once and offers it only to the family that claims the answer, so
  # `applicable?/2` below must never be true for a text the classifier calls
  # something else — `Ixway.Shape.FamilyClaimTest` holds that line.
  @impl true
  def detects, do: :log

  # Measured cold cost per byte of block content (:log):
  # one memoized classification, then the run-length fold and the `expand/1`
  # self-verify: measured 80-115 ns/byte over 25KB-258KB.
  @impl true
  def cost_per_byte_ns, do: 120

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

  defp candidate?(text) do
    byte_size(text) >= @min_bytes and Shape.detection(text) == :log
  end

  defp shape_text(text), do: if(candidate?(text), do: fold(text), else: :skip)

  @doc """
  The fold over a text: the folded form, if it is worth applying and
  provably lossless on this text, else `:skip`.

  Worth applying means at least 15% smaller. The byte floor and the log
  detection are the caller's: `shape/2` applies them to the content, the
  estimator to the recorded block it already classified.
  """
  @spec fold(text :: binary()) :: {:ok, binary()} | :skip
  def fold(text) when is_binary(text) do
    with true <- String.valid?(text) and not String.contains?(text, @brackets),
         folded = render(text),
         true <- byte_size(folded) <= (1 - @min_saving) * byte_size(text),
         {:ok, ^text} <- expand(folded) do
      {:ok, folded}
    else
      _skip -> :skip
    end
  end

  @doc """
  The inverse of the fold: the original text, or `:error` when the text is
  not something this module produced.

  A text with no marker at all expands to itself.
  """
  @spec expand(folded :: binary()) :: {:ok, binary()} | :error
  def expand(folded) when is_binary(folded) do
    folded
    |> String.split("\n")
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case expand_line(line, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> Enum.join("\n")}
      :error -> :error
    end
  end

  ## The fold

  defp render(text) do
    lines = text |> String.split("\n") |> List.to_tuple()

    lines
    |> runs(0, tuple_size(lines))
    |> Enum.map_join("\n", &fold_line(&1, lines))
  end

  # Pass one, run-length, over the index range `[from, to)`: one
  # `{index, markers}` per emitted line, the markers it carries outermost
  # first. A block of more than one line is folded within itself before it
  # is counted — the expander's block is the last `period` lines *expanded*
  # — so a line repeated inside a repeated block is stated once too, and
  # its last line carries both counts.
  defp runs(lines, from, to), do: lines |> runs(from, to, []) |> Enum.reverse()

  defp runs(_lines, from, to, acc) when from >= to, do: acc

  defp runs(lines, from, to, acc) do
    case run_at(lines, to, from, 1) do
      nil ->
        runs(lines, from + 1, to, [{from, []} | acc])

      {1, n} ->
        runs(lines, from + n, to, [{from, [{n, 1}]} | acc])

      {period, n} ->
        # The interior comes back newest first, like `acc`; oldest goes on first.
        [{last, markers} | inner] = runs(lines, from, from + period, [])
        acc = inner |> Enum.reverse() |> Enum.reduce(acc, &[&1 | &2])
        runs(lines, from + period * n, to, [{last, [{n, period} | markers]} | acc])
    end
  end

  # The shortest period whose block repeats here and saves bytes, or nil.
  defp run_at(_lines, _to, _index, period) when period > @max_period, do: nil

  defp run_at(_lines, to, index, period) when index + 2 * period > to, do: nil

  defp run_at(lines, to, index, period) do
    n = repeats(lines, to, index, period, 1)

    if n >= 2 and
         (n - 1) * block_bytes(lines, index, period) > byte_size(run_marker({n, period})),
       do: {period, n},
       else: run_at(lines, to, index, period + 1)
  end

  defp repeats(lines, to, index, period, n) do
    next = index + n * period

    if next + period <= to and block_equal?(lines, index, next, period),
      do: repeats(lines, to, index, period, n + 1),
      else: n
  end

  defp block_equal?(lines, i, j, period) do
    Enum.all?(0..(period - 1)//1, &(elem(lines, i + &1) == elem(lines, j + &1)))
  end

  # The block's bytes as they sit in the text: each line plus its newline.
  defp block_bytes(lines, index, period) do
    Enum.reduce(index..(index + period - 1)//1, 0, &(&2 + byte_size(elem(lines, &1)) + 1))
  end

  # Pass two, shared ends, then the line is rendered: head reference, the
  # middle, tail reference, run markers innermost first, the carriage
  # return it came with.
  defp fold_line({index, markers}, lines) do
    {body, eol} = split_eol(elem(lines, index))
    body = if index > 0, do: fold_shared(body, body_of(elem(lines, index - 1))), else: body
    body <> (markers |> Enum.reverse() |> Enum.map_join(&run_marker/1)) <> eol
  end

  defp fold_shared(body, previous) do
    k = worthwhile(shared_prefix(body, previous), &prefix_marker/1)
    s = worthwhile(shared_suffix(body, previous, k), &suffix_marker/1)

    reference(k, &prefix_marker/1) <>
      binary_part(body, k, byte_size(body) - k - s) <> reference(s, &suffix_marker/1)
  end

  defp worthwhile(n, marker) when n >= @min_shared do
    if n > byte_size(marker.(n)), do: n, else: 0
  end

  defp worthwhile(_n, _marker), do: 0

  defp reference(0, _marker), do: ""
  defp reference(n, marker), do: marker.(n)

  defp shared_prefix(body, previous) do
    [body, previous] |> :binary.longest_common_prefix() |> prefix_boundary(body)
  end

  # The suffix is taken over what the prefix left, so the two never overlap.
  defp shared_suffix(body, previous, k) do
    rest = binary_part(body, k, byte_size(body) - k)
    previous_rest = binary_part(previous, k, byte_size(previous) - k)

    [rest, previous_rest] |> :binary.longest_common_suffix() |> suffix_boundary(rest)
  end

  # A cut at byte k of the body must start a character and must not split a
  # run of letters and digits; back off until it does neither.
  defp prefix_boundary(k, body) when k <= 0 or k >= byte_size(body), do: max(k, 0)

  defp prefix_boundary(k, body) do
    if splits?(:binary.at(body, k - 1), :binary.at(body, k)),
      do: prefix_boundary(k - 1, body),
      else: k
  end

  # The same rule for the cut `s` bytes before the end of `rest`.
  defp suffix_boundary(s, rest) when s <= 0 or s >= byte_size(rest), do: max(s, 0)

  defp suffix_boundary(s, rest) do
    cut = byte_size(rest) - s

    if splits?(:binary.at(rest, cut - 1), :binary.at(rest, cut)),
      do: suffix_boundary(s - 1, rest),
      else: s
  end

  defp splits?(before, at), do: continuation?(at) or (alnum?(before) and alnum?(at))

  defp continuation?(byte), do: band(byte, 0xC0) == 0x80

  defp alnum?(byte),
    do: byte in ?0..?9 or byte in ?a..?z or byte in ?A..?Z or byte >= 0x80

  defp run_marker({n, 1}), do: " #{@open}#{@times}#{n}#{@close}"
  defp run_marker({n, period}), do: " #{@open}#{period} lines #{@times}#{n}#{@close}"

  defp prefix_marker(k), do: "#{@open}=#{k}#{@close}"
  defp suffix_marker(s), do: "#{@open}#{s}=#{@close}"

  ## The inverse

  # `acc` holds the lines expanded so far, newest first; a reference reads
  # its head, a block repeat takes its first `period` members. Each taker
  # removes its marker when it is well-formed and leaves the body alone
  # otherwise, and a bracket still standing afterwards is the error.
  defp expand_line(line, acc) do
    {body, eol} = split_eol(line)
    {body, runs} = take_runs(body, [])

    with {:ok, body} <- take_suffix(body, acc),
         {:ok, body} <- take_prefix(body, acc),
         false <- String.contains?(body, @brackets) do
      emit(body <> eol, runs, acc)
    else
      _malformed -> :error
    end
  end

  # Run markers are stripped from the right, so the outermost is taken
  # first and the list comes out innermost first — the order to apply them.
  defp take_runs(body, runs) do
    case take_run(body) do
      {body, nil} -> {body, runs}
      {body, run} -> take_runs(body, [run | runs])
    end
  end

  # A run marker is the last ` ⟨` of the body through its end. A head
  # reference has nothing before it, so it is never that.
  defp take_run(body) do
    with true <- String.ends_with?(body, @close),
         [_at | _rest] = matches <- :binary.matches(body, " " <> @open),
         {at, _len} = List.last(matches),
         {:ok, run} <- parse_run(binary_part(body, at, byte_size(body) - at)) do
      {binary_part(body, 0, at), run}
    else
      _none -> {body, nil}
    end
  end

  defp parse_run(" " <> @open <> @times <> rest) do
    with {:ok, n} <- closed_count(rest, 2), do: {:ok, {n, 1}}
  end

  defp parse_run(" " <> @open <> rest) do
    with [period, n] <- String.split(rest, " lines " <> @times, parts: 2),
         {:ok, period} <- count(period, 2),
         {:ok, n} <- closed_count(n, 2) do
      {:ok, {n, period}}
    else
      _malformed -> :error
    end
  end

  defp take_suffix(body, acc) do
    with true <- String.ends_with?(body, "=" <> @close),
         [_at | _rest] = matches <- :binary.matches(body, @open),
         {at, _len} = List.last(matches),
         {:ok, s} <- parse_suffix(binary_part(body, at, byte_size(body) - at)),
         [previous | _older] <- acc,
         previous = body_of(previous),
         true <- s <= byte_size(previous) do
      {:ok, binary_part(body, 0, at) <> binary_part(previous, byte_size(previous) - s, s)}
    else
      _none -> {:ok, body}
    end
  end

  defp parse_suffix(@open <> rest) do
    case String.split(rest, "=" <> @close) do
      [digits, ""] -> count(digits, 1)
      _malformed -> :error
    end
  end

  defp take_prefix(@open <> "=" <> rest = body, acc) do
    with [digits, tail] <- String.split(rest, @close, parts: 2),
         {:ok, k} <- count(digits, 1),
         [previous | _older] <- acc,
         previous = body_of(previous),
         true <- k <= byte_size(previous) do
      {:ok, binary_part(previous, 0, k) <> tail}
    else
      _none -> {:ok, body}
    end
  end

  defp take_prefix(body, _acc), do: {:ok, body}

  # `digits⟩` — the count and the closing bracket, nothing after it.
  defp closed_count(rest, min) do
    case String.split(rest, @close) do
      [digits, ""] -> count(digits, min)
      _malformed -> :error
    end
  end

  # Plain decimal, no sign, no leading zero, at least `min`.
  defp count(<<first, rest::binary>> = digits, min) when first in ?1..?9 do
    if digits?(rest) and String.to_integer(digits) >= min,
      do: {:ok, String.to_integer(digits)},
      else: :error
  end

  defp count(_digits, _min), do: :error

  defp digits?(<<digit, rest::binary>>) when digit in ?0..?9, do: digits?(rest)
  defp digits?(<<>>), do: true
  defp digits?(_other), do: false

  defp emit(line, runs, acc) do
    Enum.reduce_while(runs, {:ok, [line | acc]}, fn run, {:ok, acc} ->
      case repeat(run, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp repeat({n, period}, acc) do
    block = acc |> Enum.take(period) |> Enum.reverse()

    if length(block) == period,
      do: {:ok, Enum.reduce(1..(n - 1)//1, acc, fn _i, acc -> prepend(block, acc) end)},
      else: :error
  end

  defp prepend(block, acc), do: Enum.reduce(block, acc, &[&1 | &2])

  # A line is its body and the carriage return it may end with; references
  # and markers are about the body, so a CRLF log folds exactly like an LF
  # one and the `\r` rides along untouched.
  defp split_eol(line) do
    if String.ends_with?(line, "\r"),
      do: {binary_part(line, 0, byte_size(line) - 1), "\r"},
      else: {line, ""}
  end

  defp body_of(line), do: line |> split_eol() |> elem(0)
end
