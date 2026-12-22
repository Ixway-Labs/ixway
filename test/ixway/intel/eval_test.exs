defmodule Ixway.Intel.EvalTest do
  @moduledoc """
  Pins the holdout's *honesty*, not its numbers: the split is by session and
  deterministic, no session straddles the halves, empty halves refuse, and a
  cleanly separable synthetic corpus scores cleanly — live quality is
  `mix ixway.intel.eval`'s job on a labeled deployment (ADR-0030 posture).
  """

  use Ixway.DataCase, async: true

  alias Ixway.Intel.{Eval, FingerprintedTurn, Generation, TurnFingerprint}
  alias Ixway.Observe.{Agent, Message, Session}
  alias Ixway.Observe.Extract.{LabeledTurn, TurnInsight}
  alias Ixway.Repo

  @generation %Generation{
    model_id: "intel-stub",
    model_revision: "stub-rev-1",
    pipeline_version: "test-pipeline-v1"
  }

  defp anchor("fix"), do: Nx.tensor([1.0, 0.0, 0.0, 0.0])
  defp anchor("research"), do: Nx.tensor([0.0, 1.0, 0.0, 0.0])

  test "an empty corpus refuses rather than reporting" do
    assert Eval.holdout(@generation) == {:error, {:corpus_too_small, 0, 0}}
  end

  test "bucketing is a pure function of the session id, over the whole range" do
    # Not `bucket(id) == bucket(id)`, which holds for `def bucket(_), do: 0`:
    # distinct ids must reach distinct buckets, and the range must be used.
    buckets = for index <- 1..200, do: Eval.bucket(session_uuid(index))

    assert Enum.all?(buckets, &(&1 in 0..9))
    assert length(Enum.uniq(buckets)) == 10
    assert buckets == for(index <- 1..200, do: Eval.bucket(session_uuid(index)))
  end

  test "the split is by session: every turn of a session lands on one side" do
    # Two sessions, four turns each with *distinct* content. A split that
    # bucketed turns instead of sessions would scatter them, so asserting
    # each side's size is a multiple of four is what makes the honesty
    # property fail when it breaks.
    for {index, activity} <- [{train_index(), "fix"}, {test_index(), "research"}] do
      for turn <- 1..4, do: seed_session!(index, activity, turn)
    end

    assert {:ok, report} = Eval.holdout(@generation)

    assert report.train == 4
    assert report.test == 4
  end

  test "a separable corpus scores cleanly across a real session split" do
    # Deterministic session ids, deliberately: with random UUIDs the 70/30
    # bucket draw is fresh every run, and ~1 run in 140 puts all 14 sessions
    # on one side and turns this test red with nothing changed — precisely
    # the "passes the day it is written" trap AGENTS.md warns about.
    for index <- 1..14 do
      activity = if rem(index, 2) == 0, do: "fix", else: "research"
      seed_session!(index, activity)
    end

    assert {:ok, report} = Eval.holdout(@generation)

    assert report.train > 0
    assert report.test > 0
    assert report.train + report.test == 14

    # Tight jitter around orthogonal anchors: everything is covered at the
    # default threshold and every transfer lands in its own activity.
    assert report.coverage == 1.0
    assert report.activity_accuracy == 1.0
    assert report.domain_accuracy == 1.0
  end

  test "content shared across the split is dropped from test, and counted" do
    # The same digest hash in a train session and a test session: one
    # fingerprint row, two anchors. Scoring it would be scoring a memo hit.
    train = train_index()
    test = test_index()

    fingerprint = insert_fingerprint!("shared-content", "fix", 1)
    anchor_in_session!(train, fingerprint)
    anchor_in_session!(test, fingerprint)

    # Plus enough distinct content that both halves still have rows.
    for turn <- 1..3, do: seed_session!(train, "fix", turn)
    for turn <- 1..3, do: seed_session!(test, "research", turn)

    assert {:ok, report} = Eval.holdout(@generation)

    assert report.shared_dropped == 1
    assert report.test == 3
  end

  defp seed_session!(index, activity, turn \\ 1) do
    fingerprint = insert_fingerprint!("eval-#{index}-#{turn}", activity, index * 100 + turn)
    anchor_in_session!(index, fingerprint, activity, turn, DateTime.utc_now())
  end

  # A session id that is a pure function of its index, so the hash split is
  # fixed for the life of the test rather than redrawn every run.
  defp session_uuid(index) do
    <<uuid::binary-16, _rest::binary>> = :crypto.hash(:sha256, "ixway-eval-session-#{index}")
    Ecto.UUID.load!(uuid)
  end

  # An index whose session hashes into the train side (bucket >= 3), and one
  # that hashes into the test side, found by asking rather than assuming.
  defp train_index, do: Enum.find(1..100, &(Eval.bucket(session_uuid(&1)) >= 3))
  defp test_index, do: Enum.find(1..100, &(Eval.bucket(session_uuid(&1)) < 3))

  defp insert_fingerprint!(key, activity, seed) do
    {jitter, _key} = Nx.Random.normal(Nx.Random.key(seed), shape: {4})
    vector = activity |> anchor() |> Nx.add(Nx.multiply(jitter, 0.02))
    norm = vector |> Nx.multiply(vector) |> Nx.sum() |> Nx.sqrt()
    normalized = Nx.divide(vector, norm)

    Repo.insert!(%TurnFingerprint{
      digest_hash: :crypto.hash(:sha256, "eval-digest-#{key}"),
      model_id: @generation.model_id,
      model_revision: @generation.model_revision,
      pipeline_version: @generation.pipeline_version,
      dims: 4,
      embedding: Nx.to_binary(normalized),
      bits: 64,
      epsilon: 2.0,
      fingerprint: binary_part(:crypto.hash(:sha256, "eval-fp-#{key}"), 0, 8)
    })
  end

  # Anchors a fingerprint to a fresh labeled turn inside session `index`,
  # creating the session on first use so several turns can share it.
  defp anchor_in_session!(index, fingerprint, activity \\ "fix", turn \\ 1, now \\ nil) do
    now = now || DateTime.utc_now()
    session_id = session_uuid(index)

    session =
      Repo.get(Session, session_id) ||
        Repo.insert!(%Session{
          id: session_id,
          source: "asserted",
          started_at: now,
          last_seen_at: now
        })

    agent =
      Repo.get_by(Agent, session_id: session.id) ||
        Repo.insert!(%Agent{
          id: Ecto.UUID.generate(),
          session_id: session.id,
          kind: "main",
          first_seen_at: now,
          last_seen_at: now
        })

    message =
      Repo.insert!(%Message{
        id: Ecto.UUID.generate(),
        agent_id: agent.id,
        identity: :crypto.hash(:sha256, "eval-#{index}-#{turn}-#{fingerprint.id}"),
        role: "user",
        seq: turn,
        turn_boundary: true,
        inserted_at: now
      })

    Repo.insert!(%FingerprintedTurn{turn_id: message.id, turn_fingerprint_id: fingerprint.id})

    insight =
      Repo.insert!(
        TurnInsight.changeset(%TurnInsight{}, %{
          digest_hash: :crypto.hash(:sha256, "eval-insight-#{index}-#{turn}-#{fingerprint.id}"),
          summary: "#{activity} number #{index}.#{turn}",
          activity: activity,
          domain: "software",
          keywords: [],
          model_id: "stub-model-v1",
          backend_id: "stub"
        })
      )

    Repo.insert!(%LabeledTurn{turn_id: message.id, turn_insight_id: insight.id})
    message
  end
end
