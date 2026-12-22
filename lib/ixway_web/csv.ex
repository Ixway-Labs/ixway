defmodule IxwayWeb.CSV do
  @moduledoc """
  The dashboard's CSV encoding, shared by every export route.

  No dependency: a cell is quoted when it carries a comma, a quote or a line
  break, and a quote is doubled. `nil` is an empty cell — which is how an
  unpriced amount leaves the product: blank, beside a column that counts
  the rows it left out, never a `0`.
  """

  alias Ixway.Query.Problem

  @doc "One CSV line, quoted where a cell needs it."
  @spec line(cells :: [term()]) :: String.t()
  def line(cells), do: Enum.map_join(cells, ",", &cell/1) <> "\n"

  @doc """
  A download filename: `ixway-<name>-<from>-to-<to>.csv`, the period as UTC
  dates so two exports of different months never share a name. An open
  lower bound reads `start`.
  """
  @spec filename(name :: String.t(), bounds :: {DateTime.t() | nil, DateTime.t()}) ::
          String.t()
  def filename(name, bounds), do: export_filename(name, bounds, "csv")

  @doc """
  `filename/2` for an export that is not CSV: the same dated name with
  `extension` (`"cdx.json"` for a CycloneDX document).
  """
  @spec export_filename(
          name :: String.t(),
          bounds :: {DateTime.t() | nil, DateTime.t()},
          extension :: String.t()
        ) :: String.t()
  def export_filename(name, {from, to}, extension) do
    "ixway-#{name}-#{date(from)}-to-#{date(to)}.#{extension}"
  end

  defp date(nil), do: "start"
  defp date(%DateTime{} = at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  defp cell(nil), do: ""
  defp cell(true), do: "true"
  defp cell(false), do: "false"
  defp cell(%Problem{} = p), do: cell("#{p.path}: #{p.message}")
  defp cell(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp cell(%DateTime{} = at), do: DateTime.to_iso8601(at)

  # Numbers are emitted verbatim: a negative number is a number, not a formula.
  defp cell(value) when is_number(value), do: to_string(value)

  defp cell(value) when is_binary(value) do
    value = neutralise(value)

    if String.contains?(value, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(value, "\"", "\"\"") <> "\"",
      else: value
  end

  defp cell(value), do: cell(to_string(value))

  # Spreadsheet formula injection (OWASP): a text cell that opens with
  # `=`, `+`, `-`, `@`, tab or CR is read as a formula by Excel/Sheets/Calc.
  # A leading apostrophe makes it literal text. A string that is itself a
  # plain number ("-1.23") cannot run anything and stays as it is.
  @formula_lead ["=", "+", "-", "@", "\t", "\r"]
  @plain_number ~r/\A[+-]?\d+(\.\d+)?([eE][+-]?\d+)?\z/

  defp neutralise(value) do
    if String.starts_with?(value, @formula_lead) and not Regex.match?(@plain_number, value),
      do: "'" <> value,
      else: value
  end
end
