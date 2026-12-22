defmodule Ixway.Shape.Classify do
  @moduledoc """
  Which compressor family a tool result's text belongs to — the structural
  grammar, and nothing else.

  This was `Ixway.Observe.WouldCompress`'s private detection until request
  shaping put it on the request path. `WouldCompress` is an observation-plane module:
  it `import Ecto.Query`s and streams from `Repo`. The grammar it happens to
  contain has no business being reached from the gateway plug through a
  module like that, so the grammar moved here and `WouldCompress.family/1`
  delegates. Every verdict is unchanged — the pinned corpus in
  `would_compress_test.exs` is the proof, and it is deliberately not
  duplicated here.

  ## Cheap, and why that matters more than it used to

  One JSON parse attempt, then one pass over the lines. On the request path
  three of the four shipped families gate on this function, so it is called
  once per candidate block per turn rather than once per block per report —
  `Ixway.Shape` memoizes the answer (`family/1` below is the pure kernel;
  `Ixway.Shape.detection/1` is the memoized reader) and the majority tests
  stop as soon as the verdict cannot change.

  A JSON array needs at least five maps to count as an array candidate;
  anything else that parses is an object and passes through.
  """

  @level_tokens MapSet.new(~w(ERROR WARN WARNING INFO DEBUG TRACE FATAL PANIC Traceback))
  @diff_markers ["diff --git", "@@ ", "+++ ", "--- "]

  @type family :: :json_array | :json_object | :log | :search | :diff | :text

  @doc "The compressor family a tool result's text belongs to."
  @spec family(content :: binary()) :: family()
  def family(content) when is_binary(content), do: content |> detect() |> elem(0)

  @doc """
  The family and, for `:json_array`, the decoded rows — so a caller that
  needs them does not parse the text a second time.
  """
  @spec detect(content :: binary()) :: {family(), [map()] | nil}
  def detect(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, list} when is_list(list) ->
        if length(list) >= 5 and Enum.all?(list, &is_map/1),
          do: {:json_array, list},
          else: {:json_object, nil}

      {:ok, map} when is_map(map) ->
        {:json_object, nil}

      _not_json ->
        {detect_lines(String.split(content, "\n")), nil}
    end
  end

  defp detect_lines(lines) do
    lines = Enum.reject(lines, &(String.trim(&1) == ""))
    total = length(lines)

    cond do
      at_least?(lines, &String.starts_with?(&1, @diff_markers), 2) -> :diff
      majority?(lines, total, &search_line?/1) -> :search
      majority?(lines, total, &log_line?/1) -> :log
      true -> :text
    end
  end

  # Stops at `n` rather than counting every line: the diff test only asks
  # whether two markers exist, and a 100k-line diff answers that in two.
  defp at_least?(lines, predicate, n) do
    Enum.reduce_while(lines, 0, fn line, seen ->
      seen = if predicate.(line), do: seen + 1, else: seen
      if seen >= n, do: {:halt, seen}, else: {:cont, seen}
    end) >= n
  end

  # A strict majority, decided as early as the arithmetic allows: `true` the
  # moment the count passes half, `false` the moment the lines still to check
  # cannot carry it there. `total == 0` is false — an all-blank block is
  # `:text`, which the pinned corpus asserts.
  defp majority?(_lines, 0, _predicate), do: false

  defp majority?(lines, total, predicate) do
    lines
    |> Enum.reduce_while({0, total}, fn line, {count, remaining} ->
      count = if predicate.(line), do: count + 1, else: count
      remaining = remaining - 1

      cond do
        count * 2 > total -> {:halt, :majority}
        (count + remaining) * 2 <= total -> {:halt, :impossible}
        true -> {:cont, {count, remaining}}
      end
    end)
    |> case do
      :majority -> true
      _impossible_or_exhausted -> false
    end
  end

  # `path:line:` or `path:line:col:` — grep and ripgrep's line shape. The path
  # has to look like one (a separator or an extension, no whitespace) so a
  # `10:15:30` timestamp does not read as a file called `10` at line 15.
  defp search_line?(line) do
    case String.split(line, ":", parts: 3) do
      [path, number, _rest] -> path_like?(path) and line_number?(number)
      _ -> false
    end
  end

  defp path_like?(path) do
    path != "" and not String.contains?(path, [" ", "\t"]) and String.contains?(path, ["/", "."])
  end

  defp line_number?(number) do
    match?({n, ""} when n >= 1, Integer.parse(number))
  end

  # A level token, a Go panic, a Python or JS/JVM stack frame, an exception
  # name, or a leading ISO-8601 timestamp.
  defp log_line?(line) do
    trimmed = String.trim_leading(line)

    iso_timestamp?(trimmed) or String.starts_with?(trimmed, ["File \"", "at "]) or
      String.contains?(trimmed, "panic:") or level_token?(trimmed)
  end

  defp level_token?(line) do
    line
    |> String.split([" ", "\t", "[", "]", "(", ")", ":", ","], trim: true)
    |> Enum.any?(fn token ->
      MapSet.member?(@level_tokens, token) or String.ends_with?(token, ["Error", "Exception"])
    end)
  end

  defp iso_timestamp?(<<date::binary-10, sep, h1, h2, ?:, _rest::binary>>)
       when sep in [?T, ?\s] and h1 in ?0..?9 and h2 in ?0..?9 do
    match?({:ok, _date}, Date.from_iso8601(date))
  end

  defp iso_timestamp?(_line), do: false
end
