defmodule Mix.Tasks.Ixway.Reconcile do
  @shortdoc "Reconciles a provider invoice against this deployment's computed spend"

  @moduledoc """
  "We computed $X, your invoice said $Y, here is the delta and why."

      mix ixway.reconcile invoice.csv \\
        --provider anthropic \\
        --from 2026-07-01 --to 2026-08-01 \\
        --backend anthropic \\
        --model-column Model \\
        --usage-column "Token type" \\
        --tokens-column Tokens \\
        --usd-column "Cost (USD)" \\
        --map "Input=input" --map "Output=output" \\
        --map "Prompt caching read=cache_read"

  The `--map` pairs translate the provider's usage-type vocabulary into ours
  (`Ixway.Billing.Invoice.usage_types/0`: `input | output | cache_read |
  cache_write | cache_write_5m | cache_write_1h`). Getting one wrong is the
  failure mode worth watching for: an unmapped line is reported rather than
  dropped, and it will show up in the summary as "unmapped" with its money
  beside it.

  The dashboard's Spend page does the same thing without a shell — "Reconcile
  against an invoice" (`IxwayWeb.ReconcileLive`) reads the file, offers its
  header for the column choices, and maps each usage-type value with a
  select. Both read the invoice through `Ixway.Billing.Invoice` and reconcile
  through `Ixway.Billing.Reconciliation`, so there is one implementation.
  A cell that is not a number, a row wider or narrower than the header, or a
  file that is not UTF-8 is refused with the line it is on, never read as
  zero.

  `--backend` scopes the comparison to the backend that fronts this provider
  account. Without it, every other backend's traffic is reported as volume
  variance against an invoice that never covered it.

  The decomposition is exact — see `Ixway.Billing.Reconciliation`. A non-zero
  `unexplained` line means a row had a delta that neither term could account
  for, which is worth reading rather than rounding away.
  """

  use Mix.Task

  @requirements ["app.start"]

  alias Ixway.Billing.{Invoice, Reconciliation}

  @switches [
    provider: :string,
    from: :string,
    to: :string,
    backend: :string,
    model_column: :string,
    usage_column: :string,
    tokens_column: :string,
    usd_column: :string,
    map: :keep,
    credential_fp: :string,
    source_ref: :string
  ]

  @impl Mix.Task
  def run(args) do
    {opts, rest, _invalid} = OptionParser.parse(args, strict: @switches)

    path =
      case rest do
        [path] -> path
        _other -> Mix.raise("usage: mix ixway.reconcile INVOICE.csv --provider p --from d --to d")
      end

    invoice =
      path
      |> File.read!()
      |> Invoice.from_csv(
        provider: Keyword.get(opts, :provider, "unknown"),
        from: parse_date!(opts, :from),
        to: parse_date!(opts, :to),
        credential_fp: opts[:credential_fp],
        source_ref: opts[:source_ref],
        columns: columns(opts),
        usage_types: usage_types(opts)
      )
      |> case do
        {:ok, invoice} -> invoice
        {:error, {:missing_column, name}} -> Mix.raise("no column named #{inspect(name)}")
        {:error, reason} -> Mix.raise("could not read invoice: #{Invoice.error_message(reason)}")
      end

    invoice
    |> Reconciliation.reconcile(backend_id: opts[:backend])
    |> report()
  end

  @column_switches [
    model: :model_column,
    usage_type: :usage_column,
    tokens: :tokens_column,
    usd: :usd_column
  ]

  # Each column defaults to `Invoice.default_columns/0`'s name for it — the
  # same defaults the dashboard's reconciliation page prefers when a header
  # carries them.
  defp columns(opts) do
    Enum.map(Invoice.default_columns(), fn {key, default} ->
      {key, Keyword.get(opts, Keyword.fetch!(@column_switches, key), default)}
    end)
  end

  defp usage_types(opts) do
    opts
    |> Keyword.get_values(:map)
    |> Map.new(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [from, to] -> {String.trim(from), String.trim(to)}
        _other -> Mix.raise("--map expects PROVIDER_NAME=our_name, got #{inspect(pair)}")
      end
    end)
  end

  defp parse_date!(opts, key) do
    value = Keyword.get(opts, key) || Mix.raise("--#{key} is required (YYYY-MM-DD)")

    case Date.from_iso8601(value) do
      {:ok, date} -> DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
      {:error, _reason} -> Mix.raise("--#{key} must be YYYY-MM-DD, got #{inspect(value)}")
    end
  end

  defp report(result) do
    shell = Mix.shell()

    shell.info("""

    #{result.provider} — #{Date.to_iso8601(DateTime.to_date(result.from))} to #{Date.to_iso8601(DateTime.to_date(result.to))}

      invoice        #{money(result.invoice_usd)}
      computed       #{money(result.computed_usd)}
      delta          #{money(result.delta_usd)}

      of which
        volume       #{money(result.volume_usd)}   tokens billed that ixway never saw
        rate         #{money(result.rate_usd)}   our price rows disagree with what was charged
        unexplained  #{money(result.unexplained_usd)}
    """)

    if result.unmapped_lines > 0 do
      shell.info(
        "  #{result.unmapped_lines} invoice line(s) had an unmapped usage type, " <>
          "worth #{money(result.unmapped_usd)} — add a --map for each"
      )
    end

    if result.unpriced.requests > 0 do
      shell.info(
        "  #{result.unpriced.requests} request(s) were UNPRICED; at the invoice's own blended " <>
          "rate that is about #{money(result.unpriced.estimated_usd)} (an estimate, not reconciled)"
      )
    end

    shell.info("\n  by model and usage type")

    Enum.each(result.rows, fn row ->
      shell.info(
        "    #{String.pad_trailing("#{row.model} #{row.usage_type || "?"}", 40)}" <>
          " invoice #{money(row.invoice_usd)}  computed #{money(row.computed_usd)}" <>
          "  volume #{money(row.volume_usd)}  rate #{money(row.rate_usd)}"
      )
    end)
  end

  defp money(nil), do: String.pad_leading("—", 10)

  defp money(%Decimal{} = value) do
    value |> Decimal.round(4) |> Decimal.to_string(:normal) |> then(&"$#{&1}") |> pad()
  end

  defp pad(string), do: String.pad_leading(string, 10)
end
