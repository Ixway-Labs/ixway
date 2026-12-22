defmodule Ixway.Intel.Clustering do
  @moduledoc """
  Prompt clustering over one generation's embeddings — the mechanism
  ADR-0030 promised would replace the interim word-set Jaccard, and the
  substrate the recommender needs ("these N repeated prompts should be
  deterministic software").

  `Scholar.Cluster.KMeans` under an explicit `Nx.Random.key/1`: the fit's
  default key is time-seeded, which would make every run a new answer, and a
  cluster the recommender is going to *name* has to be reproducible. k is
  chosen by silhouette over a small sweep (scored on a deterministic sample,
  because silhouette is O(n²)); the winning recipe is rendered into
  `config_version` so a changed sweep or seed is a detectable re-run.

  Rows follow the attribution convention: a run replaces its generation's
  clusters and assignments wholesale inside one transaction. Runs are
  scheduled nightly (`Ixway.Intel.ClusterWorker`) and by
  `mix ixway.intel --cluster`.

  Everything here is off the request path and reads only stored embeddings —
  no serving involved, so a proxy-only node can run it.
  """

  import Ecto.Query

  alias Ixway.Intel
  alias Ixway.Intel.{ClusterAssignment, FingerprintedTurn, Generation, PromptCluster}
  alias Ixway.Intel.TurnFingerprint
  alias Ixway.Observe.Extract.{LabeledTurn, TurnInsight}
  alias Ixway.Repo
  alias Scholar.Cluster.KMeans
  alias Scholar.Metrics.Clustering, as: ClusteringMetrics

  @k_sweep [4, 6, 8, 12, 16]
  @seed 20_260_820
  @num_runs 10
  @min_corpus 12
  @silhouette_sample 1_000
  @insert_chunk 5_000

  @doc """
  Clusters the generation's fingerprint corpus. Returns run facts, or
  `{:error, {:corpus_too_small, n}}` below #{@min_corpus} fingerprints —
  clusters of nothing would still render as insight.
  """
  @spec run(generation :: Generation.t() | :off, opts :: keyword()) ::
          {:ok, %{clusters: pos_integer(), assigned: pos_integer(), silhouette: float()}}
          | {:error, term()}
  def run(generation \\ Intel.generation(), opts \\ [])

  def run(:off, _opts), do: {:error, :unconfigured}

  def run(%Generation{} = generation, opts) do
    rows = fingerprint_rows(generation)
    n = length(rows)

    if n < @min_corpus do
      {:error, {:corpus_too_small, n}}
    else
      embeddings =
        rows
        |> Enum.map(fn row -> row.embedding |> Nx.from_binary(:f32) |> Nx.reshape({row.dims}) end)
        |> Nx.stack()

      case best_fit(embeddings, n, opts) do
        :none ->
          {:error, :no_scorable_k}

        {k, model, silhouette} ->
          num_runs = Keyword.get(opts, :num_runs, @num_runs)

          config_version =
            "ixway.cluster.v1(k=#{k},seed=#{@seed},runs=#{num_runs}," <>
              "silhouette=#{Float.round(silhouette, 4)})"

          replace(generation, rows, embeddings, model, config_version)

          :telemetry.execute([:ixway, :intel, :clustered], %{count: k, assigned: n}, %{})

          {:ok, %{clusters: k, assigned: n, silhouette: silhouette}}
      end
    end
  end

  @doc """
  The generation's clusters in the `Insights.clusters/0` shape — summary,
  member count, member turn ids — ordered by size. The summary is the most
  common labeled-turn summary among members ("what this cluster is") with an
  honest fallback when members carry no labels yet.
  """
  @spec view(generation :: Generation.t() | :off, opts :: keyword()) :: [
          %{
            cluster_index: non_neg_integer(),
            summary: String.t(),
            turns: pos_integer(),
            turn_ids: [Ecto.UUID.t()]
          }
        ]
  def view(generation \\ Intel.generation(), opts \\ [])

  def view(:off, _opts), do: []

  def view(%Generation{} = generation, opts) do
    limit = Keyword.get(opts, :limit, 40)

    members =
      Repo.all(
        from c in scoped(generation),
          join: ca in ClusterAssignment,
          on: ca.prompt_cluster_id == c.id,
          join: a in FingerprintedTurn,
          on: a.turn_fingerprint_id == ca.turn_fingerprint_id,
          left_join: lt in LabeledTurn,
          on: lt.turn_id == a.turn_id,
          left_join: ti in TurnInsight,
          on: ti.id == lt.turn_insight_id,
          select: %{cluster_index: c.cluster_index, turn_id: a.turn_id, summary: ti.summary}
      )

    members
    |> Enum.group_by(& &1.cluster_index)
    |> Enum.map(fn {index, rows} ->
      %{
        # The cluster's address: `/turns?cluster=<index>` in this generation.
        cluster_index: index,
        summary: representative_summary(rows, index),
        turns: length(rows),
        turn_ids: rows |> Enum.map(& &1.turn_id) |> Enum.sort()
      }
    end)
    |> Enum.sort_by(&{-&1.turns, &1.summary})
    |> Enum.take(limit)
  end

  defp representative_summary(rows, index) do
    rows
    |> Enum.map(& &1.summary)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.max_by(fn {_summary, count} -> count end, fn -> {nil, 0} end)
    |> case do
      {nil, _count} -> "cluster #{index} (members not yet labeled)"
      {summary, _count} -> summary
    end
  end

  defp fingerprint_rows(generation) do
    Repo.all(
      from f in TurnFingerprint,
        where: f.model_id == ^generation.model_id,
        where: f.model_revision == ^generation.model_revision,
        where: f.pipeline_version == ^generation.pipeline_version,
        order_by: [asc: f.inserted_at, asc: f.id],
        select: %{id: f.id, embedding: f.embedding, dims: f.dims}
    )
  end

  defp best_fit(embeddings, n, opts) do
    opts
    |> Keyword.get(:k_sweep, @k_sweep)
    |> Enum.filter(&(&1 < n))
    |> Enum.map(fn k ->
      model = KMeans.fit(embeddings, kmeans_opts(k, opts))
      {k, model, silhouette(embeddings, model, k, n)}
    end)
    # `Nx.to_number/1` renders a non-finite float as the atom `:nan` /
    # `:infinity`, so "a k that collapsed a sample cluster" filters out as
    # a non-number — never via NaN arithmetic, and never by winning the sweep
    # because an atom sorts above every float in Erlang's term order.
    |> Enum.filter(fn {_k, _model, score} -> is_number(score) end)
    |> case do
      [] -> :none
      scored -> Enum.max_by(scored, fn {_k, _model, score} -> score end)
    end
  end

  defp kmeans_opts(k, opts) do
    [
      num_clusters: k,
      num_runs: Keyword.get(opts, :num_runs, @num_runs),
      key: Nx.Random.key(@seed)
    ]
  end

  # Silhouette is O(n²); score a deterministic head sample rather than the
  # corpus. NaN (a sweep k that collapsed a sample cluster) is rejected by
  # the `score != score` filter above.
  defp silhouette(embeddings, model, k, n) do
    sample = min(n, @silhouette_sample)
    x = Nx.slice_along_axis(embeddings, 0, sample, axis: 0)
    labels = Nx.slice_along_axis(model.labels, 0, sample, axis: 0)

    x
    |> ClusteringMetrics.silhouette_score(labels, num_clusters: k)
    |> Nx.to_number()
  end

  defp replace(generation, rows, embeddings, model, config_version) do
    labels = Nx.to_flat_list(model.labels)
    distances = assigned_distances(embeddings, model)
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      Repo.delete_all(scoped(generation))

      cluster_ids =
        model.clusters
        |> Nx.to_batched(1)
        |> Enum.with_index()
        |> Map.new(fn {centroid, index} ->
          cluster =
            Repo.insert!(%PromptCluster{
              model_id: generation.model_id,
              model_revision: generation.model_revision,
              pipeline_version: generation.pipeline_version,
              cluster_index: index,
              size: Enum.count(labels, &(&1 == index)),
              centroid: centroid |> Nx.squeeze(axes: [0]) |> Nx.to_binary(),
              config_version: config_version
            })

          {index, cluster.id}
        end)

      rows
      |> Enum.zip(Enum.zip(labels, distances))
      |> Enum.map(fn {row, {label, distance}} ->
        %{
          id: Ecto.UUID.generate(),
          turn_fingerprint_id: row.id,
          prompt_cluster_id: Map.fetch!(cluster_ids, label),
          distance: distance,
          inserted_at: now
        }
      end)
      |> Enum.chunk_every(@insert_chunk)
      |> Enum.each(&Repo.insert_all(ClusterAssignment, &1))
    end)
  end

  defp assigned_distances(embeddings, model) do
    # transform/2 gives every sample's distance to every centroid; keep each
    # sample's distance to its own.
    model
    |> KMeans.transform(embeddings)
    |> Nx.take_along_axis(Nx.new_axis(model.labels, 1), axis: 1)
    |> Nx.squeeze(axes: [1])
    |> Nx.to_flat_list()
  end

  defp scoped(generation) do
    from c in PromptCluster,
      where: c.model_id == ^generation.model_id,
      where: c.model_revision == ^generation.model_revision,
      where: c.pipeline_version == ^generation.pipeline_version
  end
end
