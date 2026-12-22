defmodule Ixway.Capabilities.CSV do
  @moduledoc """
  Just enough RFC 4180 to read a benchmark publisher's CSV, and no dependency.

  Epoch's files need three things a `String.split/2` cannot do: quoted fields
  containing the delimiter, doubled quotes inside a quoted field, and
  **embedded newlines** — `Training compute notes` carries multi-line prose in
  a quoted field on roughly a quarter of the rows in some files, and a
  line-oriented reader silently truncates the table at the first one.

  Deliberately small. It answers exactly what the two adapters ask: give me
  the header row and every data row as a map keyed by header. Anything a
  benchmark CSV might carry that this does not handle — a byte-order mark
  aside — is a reason to look at the file, not to grow this module.

  Both entry points are pure over a binary. `AGENTS.md`'s rule against adding
  a dependency to solve a small problem is the whole reason this exists.
  """

  @doc """
  Parses `content` into `{headers, rows}`, where each row is a list of fields.

  An empty input parses to `{[], []}`. A trailing newline does not produce a
  final empty row; a genuinely blank line in the middle does, because a blank
  line inside a CSV is a one-field row and dropping it silently would shift
  nothing but could hide a malformed file.
  """
  @spec parse(content :: binary()) :: {headers :: [String.t()], rows :: [[String.t()]]}
  def parse(content) when is_binary(content) do
    case content |> strip_bom() |> rows([], [], "", false) do
      [] -> {[], []}
      [headers | rows] -> {headers, rows}
    end
  end

  @doc """
  Parses `content` into a list of maps keyed by the header row.

  A row shorter than the header gets `""` for the missing trailing fields; a
  row longer than the header has its surplus dropped. Both are what a
  publisher's own exporter does when a column is added, and refusing the file
  over one ragged row would make an ingest fail on data a person can read.
  """
  @spec parse_maps(content :: binary()) :: [%{String.t() => String.t()}]
  def parse_maps(content) when is_binary(content) do
    {headers, rows} = parse(content)
    headers = Enum.with_index(headers)

    Enum.map(rows, fn fields ->
      fields = List.to_tuple(fields)
      count = tuple_size(fields)

      Map.new(headers, fn {header, index} ->
        {header, if(index < count, do: elem(fields, index), else: "")}
      end)
    end)
  end

  defp strip_bom("﻿" <> rest), do: rest
  defp strip_bom(content), do: content

  # A four-state scanner over the binary: `field` accumulates the current
  # field, `row` the fields seen on this line, `acc` the completed rows, and
  # `quoted?` says whether a delimiter or a newline is data.
  defp rows("", acc, row, field, _quoted?) when row == [] and field == "", do: Enum.reverse(acc)

  defp rows("", acc, row, field, _quoted?),
    do: Enum.reverse([Enum.reverse([field | row]) | acc])

  defp rows(<<?", rest::binary>>, acc, row, field, false) when field == "",
    do: rows(rest, acc, row, field, true)

  # A quote that opens nothing — a bare `"` partway through an unquoted field
  # — is data. Publishers emit them (inches, arcseconds) and refusing the row
  # would lose a whole model's score to a character in a notes column.
  defp rows(<<?", rest::binary>>, acc, row, field, false),
    do: rows(rest, acc, row, field <> "\"", false)

  # Inside a quoted field, `""` is one literal quote and a lone `"` closes it.
  defp rows(<<?", ?", rest::binary>>, acc, row, field, true),
    do: rows(rest, acc, row, field <> "\"", true)

  defp rows(<<?", rest::binary>>, acc, row, field, true),
    do: rows(rest, acc, row, field, false)

  defp rows(<<?,, rest::binary>>, acc, row, field, false),
    do: rows(rest, acc, [field | row], "", false)

  defp rows(<<?\r, ?\n, rest::binary>>, acc, row, field, false),
    do: rows(rest, [Enum.reverse([field | row]) | acc], [], "", false)

  defp rows(<<?\n, rest::binary>>, acc, row, field, false),
    do: rows(rest, [Enum.reverse([field | row]) | acc], [], "", false)

  # A bare CR outside a quoted field is a line ending on its own (old Mac
  # exports) — but only when it is not the CR of a CRLF, which the clause
  # above already took.
  defp rows(<<?\r, rest::binary>>, acc, row, field, false),
    do: rows(rest, [Enum.reverse([field | row]) | acc], [], "", false)

  defp rows(<<char::utf8, rest::binary>>, acc, row, field, quoted?),
    do: rows(rest, acc, row, field <> <<char::utf8>>, quoted?)

  # A byte that is not valid UTF-8. Kept rather than dropped: the field is
  # data we are about to compare against a model id, and silently shortening
  # it would turn a mojibake label into a *different* label.
  defp rows(<<byte, rest::binary>>, acc, row, field, quoted?),
    do: rows(rest, acc, row, field <> <<byte>>, quoted?)
end
