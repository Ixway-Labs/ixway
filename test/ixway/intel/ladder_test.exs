defmodule Ixway.Intel.LadderTest do
  @moduledoc """
  The tiered ladder's contract: the local rung transfers a label when a
  same-generation neighbour clears the threshold, escalates when nothing
  does, resolves as an extract backend only when both halves are configured,
  and never generates a label of its own — every summary it returns came
  from an anchored insight or from the escalation backend.
  """

  use Ixway.DataCase, async: false

  alias Ixway.ExtractStubBackend
  alias Ixway.Gateway.Keys
  alias Ixway.Intel
  alias Ixway.Intel.{Ladder, TurnFingerprint}
  alias Ixway.IntelStubEmbedder
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{Digest, Eligibility, LabeledTurn, TurnInsight}
  alias Ixway.TreeCorpus

  setup do
    original_intel = Application.get_env(:ixway, Ixway.Intel)
    original_extract = Application.get_env(:ixway, Ixway.Observe.Extract)

    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)

    Application.put_env(:ixway, Ixway.Observe.Extract,
      backend: :ladder,
      escalation: ExtractStubBackend
    )

    on_exit(fn ->
      restore(Ixway.Intel, original_intel)
      restore(Ixway.Observe.Extract, original_extract)
    end)

    IntelStubEmbedder.reset()
    Process.delete(:extract_stub_calls)
    Process.delete(:extract_stub_response)
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:ixway, key)
  defp restore(key, value), do: Application.put_env(:ixway, key, value)

  defp stub_calls, do: Process.get(:extract_stub_calls, 0)

  describe "backend resolution" do
    test "both halves configured resolves the ladder" do
      assert Extract.configured_backend() == {:ok, Ladder}
    end

    test "without the intel embedder the ladder is not a backend" do
      Application.delete_env(:ixway, Ixway.Intel)
      assert Extract.configured_backend() == :off
    end

    test "without an escalation rung the ladder is not a backend" do
      Application.put_env(:ixway, Ixway.Observe.Extract, backend: :ladder)
      assert Extract.configured_backend() == :off
    end

    test "self escalation requires the classification key, not the extraction one" do
      # Earlier sandbox rows can roll back while their classification authority
      # remains in the node-local cache. Rebuild from this test's database view.
      :ok = Keys.warm_cache()
      assert Keys.key_for_role("classification") == :error

      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: :ladder,
        escalation: :self,
        model: "claude-x",
        gateway_key: "ixk_extraction-key"
      )

      assert Extract.configured_backend() == :off

      Application.put_env(:ixway, Ixway.Observe.Extract,
        backend: :ladder,
        escalation: :self,
        model: "claude-x",
        classification_key: "ixk_classification-key"
      )

      assert Extract.configured_backend() == {:ok, Ladder}

      assert Extract.escalation_backend() ==
               {:ok, Ixway.Observe.Extract.Backend.SelfClassification}
    end
  end

  describe "the local rung" do
    setup do
      TreeCorpus.seed_and_derive(store_content: true)
      [turn_id | _rest] = turn_ids = Eligibility.eligible_turn_ids()

      # A fingerprinted, labeled neighbour: the state the rung transfers from.
      assert {:ok, _how} = Intel.fingerprint_turn(turn_id, IntelStubEmbedder)

      insight =
        Repo.insert!(
          TurnInsight.changeset(%TurnInsight{}, %{
            digest_hash: :crypto.hash(:sha256, "ladder-neighbour"),
            summary: "renamed the auth plug",
            activity: "refactor",
            domain: "software",
            keywords: ["auth"],
            model_id: "stub-model-v1",
            backend_id: "stub"
          })
        )

      Repo.insert!(%LabeledTurn{turn_id: turn_id, turn_insight_id: insight.id})

      {:ok, turn_id: turn_id, turn_ids: turn_ids}
    end

    test "identical content transfers the neighbour's label with zero escalations", %{
      turn_id: turn_id
    } do
      {:ok, messages} = Digest.load_turn(turn_id)
      digest = Digest.build(messages)

      assert {:ok, %{label: label, model_id: model_id}} = Ladder.label_turn(digest)

      assert label["summary"] == "renamed the auth plug"
      assert label["activity"] == "refactor"
      assert model_id =~ "knn(intel-stub@stub-rev-1"
      assert stub_calls() == 0
    end

    test "novel content escalates", %{turn_id: _turn_id} do
      assert {:ok, %{model_id: "stub-model-v1"}} =
               Ladder.label_turn("## user\nsomething entirely unlike the corpus")

      assert stub_calls() == 1
    end

    test "an unreachable threshold escalates even identical content", %{turn_id: turn_id} do
      Application.put_env(:ixway, Ixway.Intel,
        embedder: IntelStubEmbedder,
        ladder_threshold: 1.1
      )

      {:ok, messages} = Digest.load_turn(turn_id)

      assert {:ok, %{model_id: "stub-model-v1"}} = Ladder.label_turn(Digest.build(messages))
      assert stub_calls() == 1
    end

    test "a neighbour from another generation is not a neighbour", %{turn_id: turn_id} do
      # Generation scoping, made falsifiable: re-stamp the only labeled
      # fingerprint into a different pipeline version — same bytes, same
      # embedding, incomparable unit of measurement — and the identical
      # digest must escalate instead of transferring. Deleting the
      # generation filter in `Ladder.labeled_candidates/1` turns this red.
      Repo.update_all(TurnFingerprint, set: [pipeline_version: "some-other-pipeline-v9"])

      {:ok, messages} = Digest.load_turn(turn_id)

      assert {:ok, %{model_id: "stub-model-v1"}} = Ladder.label_turn(Digest.build(messages))
      assert stub_calls() == 1
    end

    test "an absent serving escalates rather than failing the turn", %{turn_id: turn_id} do
      defmodule DownEmbedder do
        @behaviour Ixway.Intel.Embedder
        def embed(_texts), do: {:error, :serving_unavailable}
        def model_id, do: "down"
        def model_revision, do: "none"
      end

      Application.put_env(:ixway, Ixway.Intel, embedder: DownEmbedder)

      {:ok, messages} = Digest.load_turn(turn_id)

      assert {:ok, %{model_id: "stub-model-v1"}} = Ladder.label_turn(Digest.build(messages))
      assert stub_calls() == 1
    end
  end

  describe "call and session tiers" do
    test "always escalate — fingerprints are turn-grain this stage" do
      assert {:ok, _label} = Ladder.label_call("call digest")
      assert {:ok, _label} = Ladder.label_session("session digest")
      assert stub_calls() == 2
    end
  end
end
