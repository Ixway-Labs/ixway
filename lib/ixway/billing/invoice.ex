defmodule Ixway.Billing.Invoice do
  @moduledoc """
  A provider invoice, normalized to the one shape reconciliation needs.

  Every provider exports a different thing — Anthropic's console usage report,
  OpenAI's billing CSV, a Bedrock cost-and-usage report — but reconciliation
  only ever needs four facts per line: which model, which usage type, how many
  units, how much money. So the adapter surface is a **column mapping** rather
  than a parser per provider, and adding a format is a keyword list rather than
  a module.

  ## The mapping is the whole seam

      Invoice.from_csv(csv,
        provider: "anthropic",
        from: ~U[2026-07-01 00:00:00Z],
        to: ~U[2026-08-01 00:00:00Z],
        columns: [model: "Model", usage_type: "Token type", tokens: "Tokens", usd: "Cost (USD)"],
        usage_types: %{"Input" => "input", "Output" => "output"}
      )

  `usage_types` maps the provider's vocabulary onto ours (`usage_types/0`,
  the pricing engine's own meters), which is the part that actually differs
  between providers and the part most likely to be wrong. A line whose usage
  type has no mapping is **kept and marked unmapped**, never dropped: a
  silently discarded invoice line makes the reconciliation delta wrong in the
  flattering direction, since our computed total is what the missing money
  would have been compared against.

  ## Two steps, for a reader who has not chosen the columns yet

  `from_csv/2` is `read_csv/1` followed by `from_table/2`. The dashboard's
  reconciliation page needs the split: it reads the file once, offers the
  header row as the column choices (`suggest_columns/1` prefills them) and
  the chosen usage-type column's distinct values as the rows to map
  (`column_values/2`, prefilled by `suggest_usage_type/1`), and only then
  builds the invoice. `mix ixway.reconcile` calls `from_csv/2`, so the page
  and the task share one reader and one mapping.

  ## A malformed file is refused, not read as zeros

  A cell that does not parse as a number, a row whose width disagrees with
  the header, a quote that never closes, a file that is not UTF-8 text: each
  is an `{:error, reason}` naming the line, and `error_message/1` says it as
  a sentence. Reading any of them as `0` would reconcile against a smaller
  invoice than the one that was billed — the same flattering direction a
  dropped line errs in. A *blank* number cell is still zero: exports leave
  them blank on subtotal and credit rows.

  ## Fixtures are synthetic until told otherwise

  The fixtures under `test/support/fixtures/invoices/` are **synthetic** —
  hand-written in this shape, not redacted from a real bill. They exercise the
  arithmetic and the mapping, and they cannot prove the mapping matches any
  real provider's column names, because nobody has checked one against a real
  export yet. The mapping stays unverified until at least one real invoice
  period has been reconciled.
  """

  alias Ixway.Pricing.PriceRow

  @enforce_keys [:provider, :from, :to, :lines]
  defstruct [:provider, :from, :to, :lines, :total_usd, :credential_fp, :source_ref]

  @type line :: %{
          model: String.t(),
          usage_type: String.t() | nil,
          tokens: integer(),
          usd: Decimal.t(),
          raw_usage_type: String.t()
        }

  @type t :: %__MODULE__{
          provider: String.t(),
          from: DateTime.t(),
          to: DateTime.t(),
          lines: [line()],
          total_usd: Decimal.t(),
          credential_fp: String.t() | nil,
          source_ref: String.t() | nil
        }

  @typedoc """
  A read but not yet mapped export: the trimmed header, and every non-blank
  row with the line number it started on, kept so an error can name it.
  """
  @type table :: %{
          header: [String.t()],
          rows: [{line_number :: pos_integer(), fields :: [String.t()]}]
        }

  @type column_key :: :model | :usage_type | :tokens | :usd

  @type error ::
          :empty
          | :not_utf8
          | {:unterminated_quote, line :: pos_integer()}
          | {:ragged_row, line :: pos_integer(), fields :: non_neg_integer(),
             expected :: non_neg_integer()}
          | {:missing_column, name :: String.t()}
          | {:bad_number, line :: pos_integer(), column :: String.t(), value :: String.t()}

  @column_keys [:model, :usage_type, :tokens, :usd]

  # The column names `mix ixway.reconcile` assumes when it is not told
  # otherwise. They are the synthetic fixtures' names, not any provider's,
  # which is why `suggest_columns/1` falls back to what a header's names say
  # when these are absent.
  @default_columns [model: "Model", usage_type: "Token type", tokens: "Tokens", usd: "Cost (USD)"]

  @doc "The four columns an invoice line is read from, in the order they are chosen."
  @spec column_keys() :: [column_key()]
  def column_keys, do: @column_keys

  @doc """
  The column names assumed when none are given: the synthetic fixtures'
  shape, not a known provider's.
  """
  @spec default_columns() :: [{column_key(), String.t()}]
  def default_columns, do: @default_columns

  @doc """
  The usage types an invoice line can be mapped onto: the pricing engine's
  own meters, so a mapped invoice line and a computed line meet on one key.
  """
  @spec usage_types() :: [String.t()]
  def usage_types, do: PriceRow.usage_types()

  @doc """
  Parses a provider export into an invoice.

  Required options: `:provider`, `:from`, `:to`, `:columns`. Optional:
  `:usage_types` (defaults to identity), `:credential_fp`, `:source_ref`.
  """
  @spec from_csv(csv :: String.t(), opts :: keyword()) :: {:ok, t()} | {:error, error()}
  def from_csv(csv, opts) when is_binary(csv) do
    with {:ok, table} <- read_csv(csv), do: from_table(table, opts)
  end

  @doc """
  Builds an invoice from an export `read_csv/1` has already read. Takes the
  same options as `from_csv/2`.
  """
  @spec from_table(table :: table(), opts :: keyword()) :: {:ok, t()} | {:error, error()}
  def from_table(%{header: header, rows: rows}, opts) do
    columns = Keyword.fetch!(opts, :columns)
    usage_types = Keyword.get(opts, :usage_types, %{})

    with {:ok, indexes} <- column_indexes(header, columns),
         {:ok, lines} <- lines(rows, indexes, columns, usage_types) do
      {:ok,
       %__MODULE__{
         provider: Keyword.fetch!(opts, :provider),
         from: Keyword.fetch!(opts, :from),
         to: Keyword.fetch!(opts, :to),
         lines: lines,
         total_usd: Enum.reduce(lines, Decimal.new(0), &Decimal.add(&2, &1.usd)),
         credential_fp: Keyword.get(opts, :credential_fp),
         source_ref: Keyword.get(opts, :source_ref)
       }}
    end
  end

  @doc "Lines whose usage type had no mapping — reported, never silently dropped."
  @spec unmapped(t()) :: [line()]
  def unmapped(%__MODULE__{lines: lines}), do: Enum.filter(lines, &is_nil(&1.usage_type))

  @doc """
  The distinct values of one column, in the order they first appear: what a
  reader maps when that column is the usage type. `[]` when the header has
  no such column.
  """
  @spec column_values(table :: table(), column :: String.t()) :: [String.t()]
  def column_values(%{header: header, rows: rows}, column) do
    case Enum.find_index(header, &(&1 == column)) do
      nil -> []
      index -> rows |> Enum.map(fn {_line, fields} -> at(fields, index) end) |> Enum.uniq()
    end
  end

  @doc """
  A first guess at which header names the four columns, for a reader to
  confirm. `default_columns/0`'s names win where they appear; otherwise a
  name that says what the column holds ("model", "usage type", "tokens",
  "USD" or "cost"). A column is never offered for two roles, and a role no
  header resembles is `nil` rather than a guess.
  """
  @spec suggest_columns(header :: [String.t()]) :: [{column_key(), String.t() | nil}]
  def suggest_columns(header) do
    names = Enum.reject(header, &(&1 == ""))

    {suggested, _taken} =
      Enum.map_reduce(@column_keys, MapSet.new(), fn key, taken ->
        free = Enum.reject(names, &MapSet.member?(taken, &1))
        name = Enum.find_value(column_hints(key), &find_name(free, &1))
        {{key, name}, if(name, do: MapSet.put(taken, name), else: taken)}
      end)

    suggested
  end

  defp find_name(names, hint), do: Enum.find(names, &hint.(String.downcase(&1)))

  defp column_hints(key) do
    exact = String.downcase(Keyword.fetch!(@default_columns, key))
    [(&(&1 == exact)) | contains_hints(key)]
  end

  defp contains_hints(:model), do: [&String.contains?(&1, "model")]

  defp contains_hints(:usage_type),
    do: [&String.contains?(&1, ["usage type", "usage_type", "token type", "token_type"])]

  defp contains_hints(:tokens), do: [&String.contains?(&1, ["tokens", "quantity"])]

  defp contains_hints(:usd),
    do: [&String.contains?(&1, "usd"), &String.contains?(&1, ["cost", "amount"])]

  @doc """
  What a provider's usage-type label means in our vocabulary, when that is
  certain: our own names in any case or spacing, the plain input and output
  labels and their `_tokens` spellings, a cache read, and a cache write that
  names its duration. A cache write that does not say whether it was held
  five minutes or an hour is `nil`: a guessed duration would move money
  between two price rows without anyone having decided it should.
  """
  @spec suggest_usage_type(raw :: String.t()) :: String.t() | nil
  def suggest_usage_type(raw) when is_binary(raw) do
    words = raw |> String.downcase() |> String.split(~r/[^a-z0-9]+/, trim: true)
    plain(Enum.join(words, "_")) || cache(words)
  end

  defp plain(normalized) do
    cond do
      normalized in usage_types() -> normalized
      normalized in ~w(input input_tokens) -> "input"
      normalized in ~w(output output_tokens) -> "output"
      normalized in ~w(cached_input cached_input_tokens) -> "cache_read"
      true -> nil
    end
  end

  defp cache(words) do
    cond do
      not Enum.any?(words, &(&1 in ~w(cache cached caching))) -> nil
      Enum.any?(words, &(&1 in ~w(read reads hit hits))) -> "cache_read"
      Enum.any?(words, &(&1 in ~w(write writes creation))) -> duration(words)
      true -> nil
    end
  end

  defp duration(words) do
    cond do
      Enum.any?(words, &(&1 in ~w(1h 1hr 60m))) or adjacent?(words, "1", ~w(h hr hour)) ->
        "cache_write_1h"

      Enum.any?(words, &(&1 in ~w(5m 5min))) or adjacent?(words, "5", ~w(m min minute minutes)) ->
        "cache_write_5m"

      true ->
        nil
    end
  end

  defp adjacent?(words, number, units) do
    words
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [first, second] -> first == number and second in units end)
  end

  @doc "A reading error, as a sentence for the person who supplied the file."
  @spec error_message(reason :: error() | term()) :: String.t()
  def error_message(:empty), do: "The file is empty."

  def error_message(:not_utf8),
    do: "The file is not UTF-8 text. Export the invoice as CSV (UTF-8) and try again."

  def error_message({:unterminated_quote, line}),
    do: "A quoted field that opens on line #{line} is never closed."

  def error_message({:ragged_row, line, fields, expected}),
    do: "Line #{line} has #{fields} #{plural(fields, "field")}, but the header has #{expected}."

  def error_message({:missing_column, name}), do: ~s(The file has no column named "#{name}".)

  def error_message({:bad_number, line, column, value}),
    do: ~s(Line #{line}: "#{value}" in the #{column} column is not a number.)

  def error_message(_reason), do: "The file could not be read."

  defp plural(1, word), do: word
  defp plural(_count, word), do: word <> "s"

  ## Lines

  defp lines(rows, indexes, columns, usage_types) do
    read =
      Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
        case line(row, indexes, columns, usage_types) do
          {:ok, line} -> {:cont, {:ok, [line | acc]}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    with {:ok, lines} <- read, do: {:ok, Enum.reverse(lines)}
  end

  defp line({number, fields}, indexes, columns, usage_types) do
    raw_usage_type = at(fields, indexes.usage_type)

    with {:ok, tokens} <- cell(fields, number, indexes.tokens, columns[:tokens], &tokens/1),
         {:ok, usd} <- cell(fields, number, indexes.usd, columns[:usd], &usd/1) do
      {:ok,
       %{
         model: at(fields, indexes.model),
         usage_type: Map.get(usage_types, raw_usage_type, known(raw_usage_type)),
         raw_usage_type: raw_usage_type,
         tokens: tokens,
         usd: usd
       }}
    end
  end

  defp cell(fields, line, index, column, parse) do
    value = at(fields, index)

    case parse.(value) do
      {:ok, parsed} -> {:ok, parsed}
      :error -> {:error, {:bad_number, line, column, value}}
    end
  end

  # An export that already speaks our vocabulary needs no mapping entry.
  defp known(value), do: if(value in usage_types(), do: value)

  defp at(fields, index), do: fields |> Enum.at(index, "") |> String.trim()

  defp column_indexes(header, columns) do
    Enum.reduce_while(@column_keys, {:ok, %{}}, fn key, {:ok, acc} ->
      name = Keyword.fetch!(columns, key)

      case Enum.find_index(header, &(&1 == name)) do
        nil -> {:halt, {:error, {:missing_column, name}}}
        index -> {:cont, {:ok, Map.put(acc, key, index)}}
      end
    end)
  end

  # Thousands separators are the one decoration a token count carries;
  # anything else that is not a number is refused rather than read as 0.
  defp tokens(""), do: {:ok, 0}

  defp tokens(value) do
    with {:ok, decimal} <- decimal(String.replace(value, [",", "_", " "], "")) do
      {:ok, decimal |> Decimal.round(0) |> Decimal.to_integer()}
    end
  end

  # A dollar sign, thousands separators, and an accountant's parentheses
  # around a credit.
  defp usd(""), do: {:ok, Decimal.new(0)}

  defp usd(value) do
    cleaned = String.replace(value, ["$", ",", " "], "")

    case Regex.run(~r/^\((.*)\)$/, cleaned) do
      [_whole, inner] -> with {:ok, amount} <- decimal(inner), do: {:ok, Decimal.negate(amount)}
      nil -> decimal(cleaned)
    end
  end

  defp decimal(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> if finite?(decimal), do: {:ok, decimal}, else: :error
      _other -> :error
    end
  end

  defp finite?(decimal), do: not (Decimal.nan?(decimal) or Decimal.inf?(decimal))

  ## CSV

  @doc """
  Reads a CSV export into its header and rows, without choosing columns.

  A small RFC-4180 reader rather than a dependency: quoted fields holding
  commas, doubled quotes and line breaks are what billing exports actually
  use, and `AGENTS.md` asks that a dependency not be added for a small
  problem. A leading byte-order mark, which a spreadsheet's "CSV UTF-8"
  writes, is dropped; blank rows are skipped; every other row must be as
  wide as the header.
  """
  @spec read_csv(csv :: String.t()) :: {:ok, table()} | {:error, error()}
  def read_csv(csv) when is_binary(csv) do
    csv = strip_bom(csv)

    with :ok <- utf8(csv),
         {:ok, records} <- records(csv) do
      records |> Enum.reject(&blank?/1) |> table()
    end
  end

  defp utf8(csv), do: if(String.valid?(csv), do: :ok, else: {:error, :not_utf8})

  defp blank?({_line, fields}), do: Enum.all?(fields, &(String.trim(&1) == ""))

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(csv), do: csv

  defp table([]), do: {:error, :empty}

  defp table([{_line, header} | rows]) do
    width = length(header)

    case Enum.find(rows, fn {_line, fields} -> length(fields) != width end) do
      nil -> {:ok, %{header: Enum.map(header, &String.trim/1), rows: rows}}
      {line, fields} -> {:error, {:ragged_row, line, length(fields), width}}
    end
  end

  # Scans from one special character to the next rather than byte by byte:
  # the text between two of them is taken as one sub-binary, so a large
  # export costs a match per delimiter instead of an allocation per byte.
  defp records(csv) do
    scan(csv, %{
      pattern: :binary.compile_pattern([",", "\"", "\n", "\r"]),
      line: 1,
      start: 1,
      quote_line: nil,
      quoted?: false,
      field: [],
      fields: [],
      records: []
    })
  end

  defp scan(csv, state) do
    case :binary.match(csv, state.pattern) do
      :nomatch ->
        finish(%{state | field: [state.field, csv]})

      {at, 1} ->
        {text, <<special, rest::binary>>} = :erlang.split_binary(csv, at)
        special(special, rest, %{state | field: [state.field, text]})
    end
  end

  defp finish(%{quoted?: true, quote_line: line}), do: {:error, {:unterminated_quote, line}}
  defp finish(state), do: {:ok, state |> end_record() |> Map.fetch!(:records) |> Enum.reverse()}

  # A doubled quote inside a quoted field is one literal quote.
  defp special(?", <<?", rest::binary>>, %{quoted?: true} = state),
    do: scan(rest, %{state | field: [state.field, "\""]})

  defp special(?", rest, %{quoted?: true} = state), do: scan(rest, %{state | quoted?: false})

  defp special(?", rest, state),
    do: scan(rest, %{state | quoted?: true, quote_line: state.line})

  defp special(?,, rest, %{quoted?: true} = state),
    do: scan(rest, %{state | field: [state.field, ","]})

  defp special(?,, rest, state),
    do:
      scan(rest, %{state | field: [], fields: [IO.iodata_to_binary(state.field) | state.fields]})

  # A CRLF is one line break, inside a quoted field or out of one.
  defp special(?\r, <<?\n, rest::binary>>, state), do: special(?\n, rest, state)

  defp special(break, rest, %{quoted?: true} = state) when break in [?\n, ?\r],
    do: scan(rest, %{state | field: [state.field, "\n"], line: state.line + 1})

  defp special(break, rest, state) when break in [?\n, ?\r] do
    state = end_record(state)
    scan(rest, %{state | line: state.line + 1, start: state.line + 1})
  end

  defp end_record(state) do
    fields = Enum.reverse([IO.iodata_to_binary(state.field) | state.fields])
    %{state | field: [], fields: [], records: [{state.start, fields} | state.records]}
  end
end
