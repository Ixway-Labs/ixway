defmodule Mix.Tasks.Ixway.VerifyChain do
  @shortdoc "Audits the tamper-evident ledger chain"

  @moduledoc """
  Audits the hash chain over `gateway_requests` and reports the first
  divergence in each chain.

      mix ixway.verify_chain
      mix ixway.verify_chain --chain-id nonode@nohost
      mix ixway.verify_chain --since 2026-08-01T00:00:00Z
      mix ixway.verify_chain --mark-unverifiable <reason> --chain-id <id>

  Exits non-zero when any chain fails, so it can gate a release or run from
  cron. Coverage is always printed — a report that audited nothing must not be
  mistakable for a clean one.

  `--mark-unverifiable` is the deliberate escape hatch for rows that predate
  the versioned encoding: it stamps the named chain's unverifiable rows with
  the reason instead of re-reporting them forever. Naming the rows is the
  point — the audit stops crying wolf without pretending they verified.

  See `Ixway.Observe.Chain` for what the chain does and does not prove.
  """

  use Mix.Task

  alias Ixway.Observe.Chain

  @requirements ["app.start"]

  @switches [mark_unverifiable: :string, chain_id: :string, since: :string]

  @impl Mix.Task
  def run(argv) do
    {opts, _argv} = OptionParser.parse!(argv, strict: @switches)

    if opts[:mark_unverifiable] do
      mark(opts)
    else
      audit(opts)
    end
  end

  defp audit(opts) do
    report = Chain.verify(chain_id: opts[:chain_id], since: parse_since(opts[:since]))

    print_coverage(report)
    print_unverifiable(report)

    verified = report.rows - length(report.unverifiable)

    if report.ok? do
      Mix.shell().info("\nOK — #{verified} row(s) verified, no divergence.")
    else
      print_findings(report)
      Mix.raise("chain verification failed: #{length(report.findings)} finding(s)")
    end
  end

  # Naming the rows is the point. There is no "mark everything that fails"
  # mode, because that is indistinguishable from laundering a tampered row.
  defp mark(opts) do
    chain_id = opts[:chain_id] || Mix.raise("--mark-unverifiable requires --chain-id")

    seqs =
      opts[:mark_unverifiable]
      |> String.split(",", trim: true)
      |> Enum.map(&String.to_integer(String.trim(&1)))

    {:ok, count} = Chain.mark_unverifiable(chain_id, seqs)

    Mix.shell().info("""
    Marked #{count} row(s) in #{chain_id} as unverifiable: #{Enum.join(seqs, ", ")}

    They are now reported as a permanent gap in coverage rather than as
    tampering. This does not make them trusted — it records that this build
    cannot reproduce their hash, and the gap stays in every future report.
    """)
  end

  defp print_unverifiable(%{unverifiable: []}), do: :ok

  defp print_unverifiable(report) do
    Mix.shell().info(
      "\nUNVERIFIABLE (#{length(report.unverifiable)} row(s)) — coverage gap, not tampering:"
    )

    for finding <- report.unverifiable do
      Mix.shell().info("  #{finding.chain_id} @ chain_seq #{finding.seq} — #{finding.detail}")
    end
  end

  defp parse_since(nil), do: nil

  defp parse_since(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      {:error, reason} -> Mix.raise("--since is not an ISO8601 timestamp (#{inspect(reason)})")
    end
  end

  defp print_coverage(%{chains: []}), do: Mix.shell().info("No chains found — nothing to verify.")

  defp print_coverage(report) do
    Mix.shell().info("Chains audited:")

    for chain <- report.chains do
      Mix.shell().info(
        "  #{chain.chain_id}: #{chain.rows} row(s)" <>
          span(chain.from, chain.to) <> anchor(chain)
      )
    end
  end

  defp span(nil, _to), do: ""
  defp span(from, to), do: ", chain_seq #{from}..#{to}"

  # An anchored chain is missing rows on purpose — retention pruned them and
  # vouched for the cut. Shown distinctly so a shortened chain reads as
  # policy, not as an audit that quietly covered less.
  defp anchor(%{anchor_seq: nil}), do: ""
  defp anchor(%{anchor_seq: seq}), do: " [anchored: chain_seq <= #{seq} pruned by retention]"

  defp print_findings(report) do
    Mix.shell().error("\nDIVERGENCE:")

    for finding <- report.findings do
      Mix.shell().error(
        "  #{finding.chain_id} @ chain_seq #{finding.seq} — #{finding.kind}: #{finding.detail}"
      )
    end
  end
end
