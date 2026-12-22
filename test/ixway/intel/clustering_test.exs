defmodule Ixway.Intel.ClusteringTest do
  @moduledoc """
  Clustering contracts: reproducible under the pinned seed, replace-on-derive
  per generation, honest below the corpus floor, scoped to one generation,
  and the `view/2` shape the insights page consumes — with cluster quality
  itself left to the held-out evaluation (`mix ixway.intel.eval`), not
  ExUnit.
  """

  use Ixway.DataCase, async: true

  alias Ixway.Intel.{ClusterAssignment, Clustering, FingerprintedTurn, Generation}
  alias Ixway.Intel.{PromptCluster, TurnFingerprint}
  alias Ixway.Observe.{Agent, Message, Session}
  alias Ixway.Observe.Extract.{Insights, LabeledTurn, TurnInsight}
  alias Ixway.Query.Filter
  alias Ixway.Repo

  @generation %Generation{
    model_id: "intel-stub",
    model_revision: "stub-rev-1",
    pipeline_version: "test-pipeline-v1"
  }
  @synthetic_run_opts [num_runs: 1, k_sweep: [4, 6]]

  test "too small a corpus is a stated refusal, not an empty run" do
    seed_corpus!(2)
    assert Clustering.run(@generation) == {:error, {:corpus_too_small, 6}}
    assert Repo.aggregate(PromptCluster, :count) == 0
  end

  test "clusters, assigns every fingerprint, and is reproducible" do
    seed_corpus!(8)

    assert {:ok, facts} = Clustering.run(@generation, @synthetic_run_opts)
    assert facts.assigned == 24
    assert facts.silhouette > 0.5

    assert Repo.aggregate(ClusterAssignment, :count) == 24

    clusters = Repo.all(from c in PromptCluster, order_by: c.cluster_index)
    assert Enum.sum(Enum.map(clusters, & &1.size)) == 24
    assert [config_version] = clusters |> Enum.map(& &1.config_version) |> Enum.uniq()
    assert config_version =~ "ixway.cluster.v1(k="
    assert config_version =~ "seed=20260820"
    assert config_version =~ "runs=1"

    # Same corpus, same seed, same answer — a cluster the UI will *name*
    # cannot be a different cluster tomorrow.
    first = Repo.all(from c in PromptCluster, order_by: c.cluster_index, select: c.centroid)
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)
    second = Repo.all(from c in PromptCluster, order_by: c.cluster_index, select: c.centroid)
    assert first == second
  end

  test "a re-run replaces the generation's rows instead of accreting" do
    seed_corpus!(8)

    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)
    before_ids = Repo.all(from c in PromptCluster, select: c.id) |> MapSet.new()

    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)
    after_ids = Repo.all(from c in PromptCluster, select: c.id) |> MapSet.new()

    assert MapSet.disjoint?(before_ids, after_ids)
    assert Repo.aggregate(ClusterAssignment, :count) == 24
  end

  test "another generation's fingerprints are not this generation's corpus" do
    # Generation scoping at clustering grain: re-stamp the corpus into a
    # different pipeline version and this generation has nothing to cluster.
    # Deleting the generation filter in `fingerprint_rows/1` turns this red.
    seed_corpus!(8)
    Repo.update_all(TurnFingerprint, set: [pipeline_version: "some-other-pipeline-v9"])

    assert Clustering.run(@generation) == {:error, {:corpus_too_small, 0}}
  end

  test "an unconfigured node cannot cluster" do
    assert Clustering.run(:off) == {:error, :unconfigured}
  end

  test "an unanchored generation renders nothing — turn ids are what the page links" do
    seed_corpus!(8)
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)

    assert Clustering.view(@generation) == []
  end

  test "view/2 renders the insights shape, and says so when members are unlabeled" do
    seed_corpus!(8)
    anchor_every_fingerprint!()
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)

    clusters = Clustering.view(@generation)

    assert length(clusters) > 1
    assert Enum.sum(Enum.map(clusters, & &1.turns)) == 24

    for cluster <- clusters do
      assert %{summary: summary, turns: turns, turn_ids: turn_ids} = cluster
      assert turns == length(turn_ids)
      assert turn_ids == Enum.sort(turn_ids)
      # Nothing is labeled yet, so every cluster must say that rather than
      # inventing a name for itself.
      assert summary =~ "members not yet labeled"
    end

    # Biggest first, and `:limit` is honored.
    assert clusters == Enum.sort_by(clusters, &{-&1.turns, &1.summary})
    assert length(Clustering.view(@generation, limit: 1)) == 1
  end

  test "a labeled cluster is named by its members' most common summary" do
    seed_corpus!(8)
    anchor_every_fingerprint!()
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)
    label_every_turn!("rotate the signing key")

    assert [%{summary: "rotate the signing key"} | _rest] = Clustering.view(@generation)
  end

  test "Insights.clusters/0 prefers the embedding clusters over the Jaccard fold" do
    # Pass the generation explicitly: the dispatch only fires when the seeded
    # rows and requested generation agree, which is the point of scoping it.
    seed_corpus!(8, @generation)
    anchor_every_fingerprint!()
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)
    label_every_turn!("rotate the signing key")

    embedding = Insights.clusters(generation: @generation)

    # Three seeded neighbourhoods, so the embedding fold separates them;
    # every seeded turn is accounted for.
    assert length(embedding) > 1
    assert Enum.sum(Enum.map(embedding, & &1.turns)) == 24

    # With no embedder configured the page falls back to the word-set fold,
    # which sees one summary shared by every turn and so collapses to one.
    assert [%{turns: 24}] = Insights.clusters(generation: :off)
  end

  test "filtered embedding clusters retain only admitted turns and keep their indices" do
    seed_corpus!(8)
    anchor_every_fingerprint!()
    assert {:ok, _facts} = Clustering.run(@generation, @synthetic_run_opts)

    [cluster | _rest] = Insights.clusters(generation: @generation)
    [turn_id | _rest] = cluster.turn_ids

    insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, "filtered-cluster"),
          summary: "rotate the signing key",
          activity: "fix",
          domain: "software",
          model_id: "stub-model-v1",
          backend_id: "stub"
        })
      )

    Repo.insert!(%LabeledTurn{turn_id: turn_id, turn_insight_id: insight.id})
    filter = Filter.new(:sessions) |> Filter.put({:activity, :eq, "fix"})

    assert [%{cluster_index: index, turn_ids: [^turn_id], turns: 1}] =
             Insights.clusters(generation: @generation, filter: filter)

    assert index == cluster.cluster_index

    empty = Filter.new(:sessions) |> Filter.put({:activity, :eq, "unknown"})
    assert Insights.clusters(generation: @generation, filter: empty) == []
  end

  # Three well-separated groups on the unit sphere, plus per-point jitter:
  # structure KMeans cannot miss, deterministic by seed.
  defp seed_corpus!(count_per_group, generation \\ @generation) do
    anchors = [
      Nx.tensor([1.0, 0.0, 0.0, 0.0]),
      Nx.tensor([0.0, 1.0, 0.0, 0.0]),
      Nx.tensor([0.0, 0.0, 1.0, 0.0])
    ]

    for {anchor, group} <- Enum.with_index(anchors),
        item <- 1..count_per_group do
      {jitter, _key} = Nx.Random.normal(Nx.Random.key(group * 1000 + item), shape: {4})

      vector = anchor |> Nx.add(Nx.multiply(jitter, 0.05))
      norm = vector |> Nx.multiply(vector) |> Nx.sum() |> Nx.sqrt()
      normalized = Nx.divide(vector, norm)

      Repo.insert!(%TurnFingerprint{
        digest_hash: :crypto.hash(:sha256, "corpus-#{group}-#{item}"),
        model_id: generation.model_id,
        model_revision: generation.model_revision,
        pipeline_version: generation.pipeline_version,
        dims: 4,
        embedding: Nx.to_binary(normalized),
        bits: 64,
        epsilon: 2.0,
        fingerprint: binary_part(:crypto.hash(:sha256, "fp-#{group}-#{item}"), 0, 8)
      })
    end

    :ok
  end

  # One turn per fingerprint, all under one session — enough for `view/2` to
  # have turn ids to group and link.
  defp anchor_every_fingerprint! do
    now = DateTime.utc_now()

    session =
      Repo.insert!(%Session{
        id: Ecto.UUID.generate(),
        source: "asserted",
        started_at: now,
        last_seen_at: now
      })

    agent =
      Repo.insert!(%Agent{
        id: Ecto.UUID.generate(),
        session_id: session.id,
        kind: "main",
        first_seen_at: now,
        last_seen_at: now
      })

    TurnFingerprint
    |> Repo.all()
    |> Enum.with_index()
    |> Enum.each(fn {fingerprint, index} ->
      message =
        Repo.insert!(%Message{
          id: Ecto.UUID.generate(),
          agent_id: agent.id,
          identity: :crypto.hash(:sha256, "cluster-turn-#{index}"),
          role: "user",
          seq: index,
          turn_boundary: true,
          inserted_at: now
        })

      Repo.insert!(%FingerprintedTurn{
        turn_id: message.id,
        turn_fingerprint_id: fingerprint.id
      })
    end)
  end

  defp label_every_turn!(summary) do
    insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, summary),
          summary: summary,
          activity: "fix",
          domain: "software",
          keywords: [],
          model_id: "stub-model-v1",
          backend_id: "stub"
        })
      )

    FingerprintedTurn
    |> Repo.all()
    |> Enum.each(fn anchor ->
      Repo.insert!(%LabeledTurn{turn_id: anchor.turn_id, turn_insight_id: insight.id})
    end)
  end
end
