defmodule Ixway.IntelTest do
  @moduledoc """
  The context's contracts: config resolves like the extract tier's (complete
  opt-in or off), scheduling follows traffic and enqueues nothing when off,
  derivation memoizes by content hash within a generation, anchoring is
  additive, and the coverage invariant hunts the turn nothing ever offered.

  Async false: config lives in the application env, and the corpus seeds
  node-global block-store state.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Intel
  alias Ixway.Intel.{FingerprintedTurn, TurnFingerprint, Worker}
  alias Ixway.IntelStubEmbedder
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.TreeCorpus

  setup do
    original = Application.get_env(:ixway, Ixway.Intel)
    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Ixway.Intel, original),
        else: Application.delete_env(:ixway, Ixway.Intel)
    end)

    IntelStubEmbedder.reset()
    :ok
  end

  describe "configuration" do
    test "off by default, and on half a configuration" do
      Application.delete_env(:ixway, Ixway.Intel)
      assert Intel.embedder() == :off
      refute Intel.configured?()

      # :serving without a pinned revision is not an embedder — the revision
      # is part of the fingerprint's identity (ADR-0023), so there is nothing
      # correct a missing one could default to.
      Application.put_env(:ixway, Ixway.Intel, embedder: :serving, model_repo: "org/model")
      assert Intel.embedder() == :off
    end

    test "a complete :serving opt-in resolves the real embedder" do
      Application.put_env(:ixway, Ixway.Intel,
        embedder: :serving,
        model_repo: "org/model",
        model_revision: "abc123"
      )

      assert Intel.embedder() == Ixway.Intel.Embedder.Serving
    end

    test "a bare module atom is the embedder — the test seam" do
      assert Intel.embedder() == IntelStubEmbedder
      assert Intel.generation().model_id == "intel-stub"
    end

    test "the shipped defaults are the ones the goldens were minted under" do
      # The golden fixtures hardcode these numbers. Without this pin,
      # changing a shipped default would leave every golden green while
      # every production fingerprint changed shape.
      Application.delete_env(:ixway, Ixway.Intel)

      assert Intel.params() == %{
               bits: 256,
               epsilon: 2.0,
               seed: 84_202_608,
               sequence_length: 512
             }
    end
  end

  describe "scheduling follows traffic" do
    test "a configured node debounces one job per turn" do
      turn_id = Ecto.UUID.generate()

      assert Intel.schedule_turns([turn_id, turn_id]) == 1

      assert_enqueued(worker: Worker, args: %{"turn_id" => turn_id})
    end

    test "rescheduling pushes the timer out instead of stacking jobs" do
      turn_id = Ecto.UUID.generate()

      assert Intel.schedule_turns([turn_id]) == 1
      assert [first] = all_enqueued(worker: Worker)

      # Widen the idle window before rescheduling, so a *replaced*
      # `scheduled_at` is distinguishable from an untouched one — with one
      # window both calls land in the same second and the assertion would
      # hold either way. ADR-0039's debounce is the behaviour under test,
      # not the job count.
      Application.put_env(:ixway, Ixway.Intel,
        embedder: IntelStubEmbedder,
        turn_idle_ms: 600_000
      )

      assert Intel.schedule_turns([turn_id]) == 1

      assert [only_one] = all_enqueued(worker: Worker)
      assert only_one.id == first.id
      assert DateTime.compare(only_one.scheduled_at, first.scheduled_at) == :gt
    end

    test "an unconfigured node enqueues nothing, silently" do
      Application.delete_env(:ixway, Ixway.Intel)

      assert Intel.schedule_turns([Ecto.UUID.generate()]) == 0
      assert all_enqueued(worker: Worker) == []
    end
  end

  describe "fingerprint_turn/2" do
    setup do
      TreeCorpus.seed_and_derive(store_content: true)
      turn_ids = Eligibility.eligible_turn_ids()
      assert turn_ids != []
      {:ok, turn_ids: turn_ids}
    end

    test "derives, persists with the full generation triple, and anchors", %{
      turn_ids: [turn_id | _rest]
    } do
      assert {:ok, :derived} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)

      assert [row] = Repo.all(TurnFingerprint)
      assert row.model_id == "intel-stub"
      assert row.model_revision == "stub-rev-1"
      assert row.pipeline_version =~ "ixway.fingerprint.v1("
      assert row.dims == IntelStubEmbedder.dims()
      assert byte_size(row.embedding) == row.dims * 4
      assert byte_size(row.fingerprint) == div(row.bits, 8)

      assert [anchor] = Repo.all(FingerprintedTurn)
      assert anchor.turn_id == turn_id
      assert anchor.turn_fingerprint_id == row.id
    end

    test "the second pass over the same content is a memo hit at zero embeds", %{
      turn_ids: [turn_id | _rest]
    } do
      assert {:ok, :derived} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)
      embeds_after_first = length(IntelStubEmbedder.seen())

      assert {:ok, :memo} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)

      assert length(IntelStubEmbedder.seen()) == embeds_after_first
      assert Repo.aggregate(TurnFingerprint, :count) == 1
    end

    test "every eligible corpus turn fingerprints; recurring content shares rows", %{
      turn_ids: turn_ids
    } do
      for turn_id <- turn_ids do
        assert {:ok, _how} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)
      end

      anchors = Repo.aggregate(FingerprintedTurn, :count)
      rows = Repo.aggregate(TurnFingerprint, :count)

      assert anchors == length(turn_ids)
      # The corpus repeats content across turns (six turns over five labels
      # at the extract tier); the fingerprint tier must dedupe the same way.
      assert rows <= anchors
    end

    test "a missing turn is terminal, not retryable" do
      assert Intel.fingerprint_turn(Ecto.UUID.generate(), IntelStubEmbedder) ==
               {:error, :not_found}
    end
  end

  describe "coverage_findings/1" do
    setup do
      TreeCorpus.seed_and_derive(store_content: true)
      {:ok, turn_ids: Eligibility.eligible_turn_ids()}
    end

    test "accretion already scheduled fingerprinting for every eligible turn", %{
      turn_ids: turn_ids
    } do
      # ADR-0039 end to end: seeding the corpus runs real accretion, and with
      # an embedder configured that accretion — not a task, not an operator —
      # scheduled the intel jobs. Which is also why the "never offered"
      # finding below has to manufacture its gap by deleting them.
      scheduled = MapSet.new(all_enqueued(worker: Worker), & &1.args["turn_id"])
      assert MapSet.subset?(MapSet.new(turn_ids), scheduled)
    end

    test "flags eligible turns that nothing ever offered to the embedder", %{
      turn_ids: turn_ids
    } do
      # History from before intel was configured: turns exist, no jobs do —
      # the state `mix ixway.intel` exists to repair.
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "Ixway.Intel.Worker"))

      assert [finding] = Intel.coverage_findings()
      assert finding =~ "#{length(turn_ids)} eligible turn(s)"
    end

    test "a scheduled job is the pending path, not a gap", %{turn_ids: turn_ids} do
      Intel.schedule_turns(turn_ids)
      assert Intel.coverage_findings() == []
    end

    test "an anchored turn is covered", %{turn_ids: turn_ids} do
      for turn_id <- turn_ids do
        assert {:ok, _how} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)
      end

      assert Intel.coverage_findings() == []
    end

    test "an unconfigured node reports nothing — off is not a gap" do
      Application.delete_env(:ixway, Ixway.Intel)
      assert Intel.coverage_findings() == []
    end
  end
end
