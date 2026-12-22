defmodule Mix.Tasks.Ixway.Tokenize do
  @shortdoc "Counts stored blocks with the local tokenizer"

  @moduledoc """
  The local token count (ADR-0071), for blocks the cron has not reached yet.

      mix ixway.tokenize [--limit 50000] [--batch 500] [--status]

  Ordinarily this runs on its own: `Ixway.Observe.TokenizeWorker` is on the
  config.exs cron, so newly-stored blocks are counted without an operator
  remembering. This task is the immediate path — the first backfill over
  history, and the re-count after re-pointing at a different vocabulary.

  Unlike `mix ixway.enrich` this spends **no** API budget and needs no
  credentialed backend: the tokenizer runs inside this deployment. It costs
  CPU and nothing else, which is why it can be scheduled at all.

  `--status` reports how many blocks are waiting and counts nothing.

  ## What it does not do

  It does not make anything exact. A local tokenizer's absolute counts are
  wrong for a Claude model by an unknown margin — Anthropic does not publish
  its vocabulary — so these rows settle as `local_tokenizer`, deliberately
  outside the measured set. `mix ixway.enrich` remains the only path to a
  count the provider itself agrees with.

  ## Re-derive after a backfill

  Attribution reads `token_len` at derive time, so counting blocks does not
  retroactively change spans already attributed. `mix ixway.reingest --stale`
  re-derives them; without it the new counts apply only to traffic arriving
  afterwards.
  """

  use Mix.Task

  alias Ixway.Observe.{Tokenize, Tokenizer}

  @requirements ["app.config"]

  @switches [limit: :integer, batch: :integer, status: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    # A dev-env mix task is otherwise a second Oban node: it starts the
    # configured queues, grabs jobs it never meant to run, and leaves them
    # executing when it exits (AGENTS.md). This one has no Oban work at all.
    oban = Application.get_env(:ixway, Oban, [])
    Application.put_env(:ixway, Oban, Keyword.put(oban, :queues, false))
    {:ok, _apps} = Application.ensure_all_started(:ixway)

    cond do
      is_nil(Tokenizer.id()) ->
        Mix.shell().error("""
        No local tokenizer configured, so there is nothing to count.

        Name one WITH a pinned revision — the vocabulary is part of what a
        stored count means, so half a configuration resolves off:

            IXWAY_TOKENIZER_REPO=Xenova/gpt-4o
            IXWAY_TOKENIZER_REVISION=<a commit hash, never a branch>

        or IXWAY_TOKENIZER_FILE=/path/to/tokenizer.json for an air-gapped
        install.
        """)

        exit({:shutdown, 1})

      opts[:status] ->
        Mix.shell().info("tokenizer: #{Tokenizer.id()}")
        Mix.shell().info("blocks awaiting a count: #{Tokenize.pending()}")

      true ->
        started = System.monotonic_time(:millisecond)
        {:ok, report} = Tokenize.run(limit: opts[:limit], batch: opts[:batch])
        elapsed = System.monotonic_time(:millisecond) - started

        Mix.shell().info(
          "counted #{report.counted} block(s) in #{report.batches} batch(es) " <>
            "with #{report.tokenizer} in #{elapsed}ms; #{Tokenize.pending()} remaining"
        )
    end
  end
end
