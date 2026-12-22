defmodule Mix.Tasks.Ixway.Intel do
  @shortdoc "Backfills turn fingerprints over history; --cluster re-clusters now"

  @moduledoc """
  The fingerprint repair path. Accretion schedules fingerprinting live
  (ADR-0039 — `Ixway.Intel.schedule_turns/1` fires as traffic accretes), so
  this task exists for history: turns from before intel was configured, and
  re-derives after a generation change.

      $ mix ixway.intel               # enqueue eligible unfingerprinted turns
      $ mix ixway.intel --dry-run     # count them and stop
      $ mix ixway.intel --cluster     # also run clustering, synchronously

  ## Options

    * `--dry-run` - report the eligible/unfingerprinted count, enqueue
      nothing
    * `--cluster` - run `Ixway.Intel.Clustering` for the current generation
      after enqueueing (the nightly cron does this unprompted)

  Enqueued jobs run on the configured server via the `:intel` queue; a batch
  is dup-safe because the worker memoizes on content hash. The standing trap
  from AGENTS.md applies here as everywhere: this `mix` shell is a second
  Oban node, and any queue it starts can grab jobs it will only snooze —
  fingerprints included, if the shell lacks the `IXWAY_INTEL_*` environment.
  """

  use Mix.Task

  alias Ixway.Intel
  alias Ixway.Intel.{Clustering, Worker}

  @requirements ["app.start"]
  @switches [dry_run: :boolean, cluster: :boolean]
  @enqueue_chunk 4_000

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)
    shell = Mix.shell()

    if Intel.configured?() do
      backfill(shell, opts)
    else
      shell.error(
        "No intel embedder configured — set IXWAY_INTEL_EMBEDDER and a pinned " <>
          "IXWAY_INTEL_MODEL_REVISION (see config/runtime.exs). Nothing enqueued."
      )
    end
  end

  defp backfill(shell, opts) do
    generation = Intel.generation()
    turn_ids = Intel.unfingerprinted_turn_ids(generation)

    shell.info("Generation: #{generation.model_id}@#{generation.model_revision}")
    shell.info("  pipeline: #{generation.pipeline_version}")

    shell.info(
      "#{length(turn_ids)} eligible turn(s) without a fingerprint anchor in this generation"
    )

    if opts[:dry_run] do
      shell.info("Dry run — nothing enqueued.")
    else
      enqueue(turn_ids)
      shell.info("Enqueued #{length(turn_ids)} job(s) on the :intel queue.")
      maybe_cluster(shell, opts)
    end
  end

  # Chunked under the 65,535-parameter cap, like the extract backfill; the
  # memo makes duplicates no-ops, so a re-run is always safe.
  defp enqueue(turn_ids) do
    turn_ids
    |> Enum.map(&Worker.new(%{"turn_id" => &1}))
    |> Enum.chunk_every(@enqueue_chunk)
    |> Enum.each(&Oban.insert_all/1)
  end

  defp maybe_cluster(shell, opts) do
    if opts[:cluster] do
      case Clustering.run(Intel.generation()) do
        {:ok, facts} ->
          shell.info(
            "Clustered: #{facts.clusters} cluster(s) over #{facts.assigned} " <>
              "fingerprint(s), silhouette #{Float.round(facts.silhouette, 4)}"
          )

        {:error, {:corpus_too_small, n}} ->
          shell.info("Skipped clustering: only #{n} fingerprint(s) in this generation.")

        {:error, :unconfigured} ->
          shell.error("Clustering needs a configured embedder.")
      end
    end
  end
end
