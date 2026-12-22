defmodule Ixway.Shape.Families.Compaction do
  @moduledoc """
  Lossless schema compaction — the first shaping family, and the one the
  would-compress estimate measured.

  A tool result whose text is a JSON array of uniform maps — five or more
  elements, every one carrying the same key set — is rendered as Headroom's
  table: a `[N]{key:type,...}` header with the keys sorted, then one CSV row
  per element with the values in key order. The keys are stated once instead
  of N times, which is where the bytes go; nothing is dropped, and the model
  reads it as a table.

  ## Why it is lossless, and why that is checked rather than assumed

  `compact/1` and `decompact/1` are a pair. A column whose non-null values
  are all strings holds them raw (CSV-escaped; a null is an empty cell and
  the empty string a quoted one); every other column holds JSON literals, so
  a number, boolean, null, or nested value decodes back to exactly the term
  it was, and a column of more than one non-null type is typed `mixed` and
  held as JSON. `shape/2` does not take that on faith: it runs the inverse
  over its own output and applies the fold only when
  `decompact(compact(rows)) == {:ok, rows}` on *this* input. A fold that
  cannot prove itself lossless on a block is not applied to that block.

  ## The inverse marker

  A rendering begins with `[N]{` — bracket, row count, brace — and
  `decompact/1` refuses anything that does not parse as a header of known
  column types, exactly N records, and exactly one cell per column; a
  tampered count or an unterminated quote is `:error`, never a guess. The
  family itself only ever compacts text that parsed as a JSON array of maps,
  and a rendering is not JSON, so a tool output that merely resembles one is
  never a candidate and is never touched.

  ## Floors, and what makes blind application safe

  Two floors, the same ones `Ixway.Observe.WouldCompress` reports against,
  so the projected saving beside the operator's toggle and the saving this
  family delivers describe one thing: the text is at least 512 bytes
  (Headroom's floor — below it the bookkeeping costs more than the saving;
  the report's 50-token floor is implied for a JSON-shaped block of that
  size), and the rendering is at least 15% smaller than the text. Above
  those, `Ixway.Shape`'s inflation guard compares the re-encoded bytes and
  never applies a replacement that is not strictly smaller. Floor, self-
  verification, and guard together are what make it safe to apply to every
  block on every turn without looking at anything but the block.

  ## Wire forms

  String-form content (`kind: :string`) is the tool's text itself. Array-form
  content applies when the list is a single text block — the shape Claude
  Code sends — and that block's text is compacted in place with its other
  members kept. Any other array is declined: several text blocks, an image,
  an unknown type. The estimator sniffs the `\\n`-joined text of all-text
  parts, and two parts whose join parses as one JSON array is not a shape
  traffic produces, so the family leaves it rather than merge blocks.
  """

  @behaviour Ixway.Shape.Family

  @min_bytes 512
  @min_rows 5
  @min_saving 0.15
  @column_types ~w(string number boolean null object array mixed)

  @impl true
  def family, do: :json_array

  # The classifier verdict this family folds. `Ixway.Shape` classifies a
  # block once and offers it only to the family that claims the answer, so
  # `applicable?/2` below must never be true for a text the classifier calls
  # something else — `Ixway.Shape.FamilyClaimTest` holds that line.
  @impl true
  def detects, do: :json_array

  # Measured cold cost per byte of block content (:json_array):
  # compact/1 re-encodes every cell and decompact/1 decodes every cell back
  # for the self-verify, over a text the family has already parsed twice
  # (`applicable?/2` and `shape/2` each call `candidate/1`). Four passes over
  # the payload, and by far the most expensive fold that ships: measured
  # 285-359 ns/byte over 24KB-247KB of uniform rows.
  @impl true
  def cost_per_byte_ns, do: 360

  @impl true
  def applicable?(text, :string) when is_binary(text), do: candidate?(text)

  def applicable?([%{"type" => "text", "text" => text}], :array) when is_binary(text),
    do: candidate?(text)

  def applicable?(_value, _kind), do: false

  @impl true
  def shape(text, :string) when is_binary(text), do: fold_text(text)

  def shape([%{"type" => "text", "text" => text} = block], :array) when is_binary(text) do
    with {:ok, compacted} <- fold_text(text), do: {:ok, [Map.put(block, "text", compacted)]}
  end

  def shape(_value, _kind), do: :skip

  defp candidate?(text), do: match?({:ok, _rows}, candidate(text))

  defp candidate(text) when byte_size(text) < @min_bytes, do: :error

  defp candidate(text) do
    case Jason.decode(text) do
      {:ok, rows} when is_list(rows) -> if compactable?(rows), do: {:ok, rows}, else: :error
      _other -> :error
    end
  end

  defp fold_text(text) do
    case candidate(text) do
      {:ok, rows} -> fold(rows, byte_size(text))
      :error -> :skip
    end
  end

  @doc """
  The fold over decoded rows: the rendering, if it is worth applying and
  provably lossless on these rows, else `:skip`.

  Worth applying means at least 15% smaller than `bytes_before`, the size of
  the text the rows came from. The byte floor is the caller's: the family
  applies it to the text, the estimator to the recorded block.
  """
  @spec fold(rows :: [map()], bytes_before :: non_neg_integer()) :: {:ok, binary()} | :skip
  def fold(rows, bytes_before) when is_list(rows) and is_integer(bytes_before) do
    with true <- compactable?(rows),
         compacted = compact(rows),
         true <- byte_size(compacted) <= (1 - @min_saving) * bytes_before,
         {:ok, ^rows} <- decompact(compacted) do
      {:ok, compacted}
    else
      _skip -> :skip
    end
  end

  @doc """
  Whether a decoded list is what this family folds: at least #{@min_rows}
  maps, every one with the same key set, and every key a string free of the
  header's own delimiters.
  """
  @spec compactable?(rows :: term()) :: boolean()
  def compactable?([first | rest] = rows) when is_map(first) and length(rows) >= @min_rows do
    keys = Map.keys(first)
    size = map_size(first)

    Enum.all?(keys, &plain_key?/1) and
      Enum.all?(rest, fn row ->
        is_map(row) and map_size(row) == size and Enum.all?(keys, &Map.has_key?(row, &1))
      end)
  end

  def compactable?(_rows), do: false

  defp plain_key?(key) do
    is_binary(key) and not String.contains?(key, [":", ",", "{", "}", "\n"])
  end

  ## The rendering and its inverse

  @doc """
  Renders uniform maps as a `[N]{key:type,...}` header (keys sorted) and one
  CSV row per element, values in key order.

  Expects every element to carry the same key set, with keys free of the
  header's own delimiters — `compactable?/1` — and any row count; the
  minimum is the family's, not the rendering's.
  """
  @spec compact(rows :: [map()]) :: binary()
  def compact([]), do: "[0]{}"

  def compact([first | _rest] = rows) do
    keys = first |> Map.keys() |> Enum.sort()
    columns = Enum.map(keys, &{&1, column_type(rows, &1)})

    header =
      "[#{length(rows)}]{" <>
        Enum.map_join(columns, ",", fn {key, type} -> "#{key}:#{type}" end) <> "}"

    body =
      Enum.map_join(rows, "\n", fn row ->
        Enum.map_join(columns, ",", fn {key, type} -> cell(Map.fetch!(row, key), type) end)
      end)

    header <> "\n" <> body
  end

  @doc """
  The inverse of `compact/1`: the original list of maps, or `:error` when the
  text is not a rendering this module produced.
  """
  @spec decompact(binary()) :: {:ok, [map()]} | :error
  def decompact(binary) when is_binary(binary) do
    {header, body} =
      case String.split(binary, "\n", parts: 2) do
        [header, body] -> {header, body}
        [header] -> {header, ""}
      end

    with {:ok, count, columns} <- parse_header(header),
         {:ok, records} <- parse_csv(body),
         true <- length(records) == count,
         {:ok, rows} <- build_rows(records, columns) do
      {:ok, rows}
    else
      _ -> :error
    end
  end

  defp column_type(rows, key) do
    rows
    |> Enum.map(&json_type(Map.fetch!(&1, key)))
    |> Enum.reject(&(&1 == "null"))
    |> Enum.uniq()
    |> case do
      [] -> "null"
      [type] -> type
      _types -> "mixed"
    end
  end

  defp json_type(value) when is_binary(value), do: "string"
  defp json_type(value) when is_number(value), do: "number"
  defp json_type(value) when is_boolean(value), do: "boolean"
  defp json_type(nil), do: "null"
  defp json_type(value) when is_map(value), do: "object"
  defp json_type(value) when is_list(value), do: "array"

  defp cell(nil, "string"), do: ""
  defp cell(value, "string"), do: csv_escape(value)
  defp cell(value, _type), do: value |> Jason.encode!() |> csv_escape()

  defp csv_escape(""), do: ~s("")

  defp csv_escape(text) do
    if String.contains?(text, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(text, "\"", "\"\"") <> "\"",
      else: text
  end

  defp parse_header("[" <> rest) do
    with {count, "]{" <> columns} when count >= 0 <- Integer.parse(rest),
         {columns, "}"} <- String.split_at(columns, -1),
         {:ok, parsed} <- parse_columns(columns) do
      {:ok, count, parsed}
    else
      _ -> :error
    end
  end

  defp parse_header(_header), do: :error

  defp parse_columns(""), do: {:ok, []}

  defp parse_columns(columns) do
    columns
    |> String.split(",")
    |> Enum.reduce_while({:ok, []}, fn column, {:ok, acc} ->
      case String.split(column, ":", parts: 2) do
        [key, type] when type in @column_types -> {:cont, {:ok, [{key, type} | acc]}}
        _other -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      :error -> :error
    end
  end

  # A small CSV reader: fields split on `,`, records on `\n`, a field opening
  # with `"` runs to the next lone `"` (doubled quotes are literal) and may
  # span lines. Each field comes back as `{text, quoted?}` so a string column
  # can tell the empty string from null.
  defp parse_csv(""), do: {:ok, []}
  defp parse_csv(body), do: parse_field(body, [], [])

  defp parse_field(<<?", rest::binary>>, fields, records),
    do: parse_quoted(rest, [], fields, records)

  defp parse_field(body, fields, records), do: parse_bare(body, fields, records)

  defp parse_bare(body, fields, records) do
    case :binary.match(body, [",", "\n"]) do
      {pos, 1} ->
        <<value::binary-size(^pos), sep, rest::binary>> = body
        continue(sep, rest, {value, false}, fields, records)

      :nomatch ->
        {:ok, finish({body, false}, fields, records)}
    end
  end

  defp parse_quoted(body, acc, fields, records) do
    case :binary.match(body, "\"") do
      :nomatch ->
        :error

      {pos, 1} ->
        <<chunk::binary-size(^pos), ?", rest::binary>> = body
        close_quoted(rest, [acc, chunk], fields, records)
    end
  end

  defp close_quoted(<<?", rest::binary>>, acc, fields, records),
    do: parse_quoted(rest, [acc, ?"], fields, records)

  defp close_quoted(<<sep, rest::binary>>, acc, fields, records) when sep in [?,, ?\n],
    do: continue(sep, rest, {IO.iodata_to_binary(acc), true}, fields, records)

  defp close_quoted(<<>>, acc, fields, records),
    do: {:ok, finish({IO.iodata_to_binary(acc), true}, fields, records)}

  defp close_quoted(_rest, _acc, _fields, _records), do: :error

  defp continue(?,, rest, field, fields, records),
    do: parse_field(rest, [field | fields], records)

  defp continue(?\n, rest, field, fields, records),
    do: parse_field(rest, [], [Enum.reverse([field | fields]) | records])

  defp finish(field, fields, records),
    do: Enum.reverse([Enum.reverse([field | fields]) | records])

  defp build_rows(records, columns) do
    records
    |> Enum.reduce_while({:ok, []}, fn fields, {:ok, rows} ->
      case build_row(fields, columns) do
        {:ok, row} -> {:cont, {:ok, [row | rows]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      :error -> :error
    end
  end

  defp build_row(fields, columns) when length(fields) == length(columns) do
    columns
    |> Enum.zip(fields)
    |> Enum.reduce_while({:ok, %{}}, fn {{key, type}, field}, {:ok, row} ->
      case decode_cell(field, type) do
        {:ok, value} -> {:cont, {:ok, Map.put(row, key, value)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp build_row(_fields, _columns), do: :error

  defp decode_cell({"", false}, "string"), do: {:ok, nil}
  defp decode_cell({value, _quoted?}, "string"), do: {:ok, value}

  defp decode_cell({value, _quoted?}, _type) do
    case Jason.decode(value) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> :error
    end
  end
end
