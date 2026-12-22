defmodule Ixway.Intel.ClusterWorker do
  @moduledoc """
  Nightly re-cluster (config.exs cron, beside the retention sweep): policy
  runs on a schedule rather than waiting for an operator to remember. A node
  without intel configured skips quietly — the cron fires everywhere, being
  off is configuration — and a corpus still too small to cluster is a
  skipped run, not an error to retry into.
  """

  use Oban.Worker, queue: :intel, max_attempts: 3

  alias Ixway.Intel
  alias Ixway.Intel.Clustering

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    # Anything unexpected inside the run raises, and a raise is Oban's
    # ordinary retry path — no clause needed for it.
    case Clustering.run(Intel.generation()) do
      {:ok, _facts} -> :ok
      {:error, :unconfigured} -> :ok
      {:error, {:corpus_too_small, _n}} -> :ok
      # Every k in the sweep produced an unscorable silhouette (a degenerate
      # corpus, e.g. every embedding identical). Nothing to retry into.
      {:error, :no_scorable_k} -> :ok
    end
  end
end
