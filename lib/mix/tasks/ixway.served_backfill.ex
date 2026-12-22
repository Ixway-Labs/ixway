defmodule Mix.Tasks.Ixway.ServedBackfill do
  @shortdoc "Preview or backfill provider-reported serving from retained captures"
  @moduledoc """
  Fills `served_model` and its companions (ADR-0295) on ledger rows settled
  before settlement recorded them, from retained raw captures.

      mix ixway.served_backfill
      mix ixway.served_backfill --execute --seconds 60 --batch 200

  The default previews the eligible count. `--execute` runs bounded
  batches until the scan ends or the time budget is spent; re-running is
  safe. Only rows whose hash does not cover the served fields
  (`hash_version < 5`), whose bytes were relayed from the provider, and
  that have a capture are touched; see `Ixway.Observe.ServedBackfill`.

  Use the release VM or an isolated build: compiling in a checkout beneath a
  running development gateway interrupts traffic. Queues are disabled before
  this task boots, so it cannot steal unrelated jobs.
  """
  use Mix.Task

  alias Ixway.Observe.ServedBackfill

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [execute: :boolean, seconds: :integer, batch: :integer])

    if rest != [] or invalid != [], do: Mix.raise("unsupported served backfill argument")
    seconds = Keyword.get(opts, :seconds, 60)
    batch = Keyword.get(opts, :batch, 200)

    if seconds not in 1..3600 or batch not in 1..1000,
      do: Mix.raise("invalid execution budget or batch size")

    Application.load(:ixway)

    oban =
      Application.get_env(:ixway, Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    Application.put_env(:ixway, Oban, oban)
    Mix.Task.run("app.start")
    Mix.shell().info(Jason.encode!(%{pending: ServedBackfill.pending()}))

    if opts[:execute] do
      deadline = System.monotonic_time(:millisecond) + seconds * 1000
      totals = pass(batch, deadline, nil, %{scanned: 0, written: 0, no_model: 0})
      Mix.shell().info(Jason.encode!(totals))
    end
  end

  defp pass(batch, deadline, cursor, totals) do
    summary = ServedBackfill.run(limit: batch, after: cursor)

    totals =
      Map.merge(totals, Map.take(summary, [:scanned, :written, :no_model]), fn _key, a, b ->
        a + b
      end)

    if summary.cursor && System.monotonic_time(:millisecond) < deadline,
      do: pass(batch, deadline, summary.cursor, totals),
      else: totals
  end
end
