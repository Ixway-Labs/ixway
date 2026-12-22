defmodule Ixway.Intel.WorkerTest do
  @moduledoc """
  The worker's retry discipline, mirroring the extract worker's: snooze when
  this node is unconfigured or the serving is away, cancel only what cannot
  ever succeed, retry the rest.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Intel.{FingerprintedTurn, Worker}
  alias Ixway.IntelStubEmbedder
  alias Ixway.Observe.Extract.Eligibility
  alias Ixway.TreeCorpus

  defmodule UnavailableEmbedder do
    @behaviour Ixway.Intel.Embedder
    def embed(_texts), do: {:error, :serving_unavailable}
    def model_id, do: "unavailable"
    def model_revision, do: "none"
  end

  setup do
    original = Application.get_env(:ixway, Ixway.Intel)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, Ixway.Intel, original),
        else: Application.delete_env(:ixway, Ixway.Intel)
    end)

    IntelStubEmbedder.reset()
    :ok
  end

  defp perform(turn_id), do: Worker.perform(%Oban.Job{args: %{"turn_id" => turn_id}})

  test "an unconfigured node snoozes — off describes the node, not the job" do
    Application.delete_env(:ixway, Ixway.Intel)
    assert {:snooze, 60} = perform(Ecto.UUID.generate())
  end

  test "an absent serving snoozes — the work waits for the model" do
    Application.put_env(:ixway, Ixway.Intel, embedder: UnavailableEmbedder)
    TreeCorpus.seed_and_derive(store_content: true)
    [turn_id | _rest] = Eligibility.eligible_turn_ids()

    assert {:snooze, 60} = perform(turn_id)
  end

  test "a deleted turn cancels" do
    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)
    assert {:cancel, :turn_missing} = perform(Ecto.UUID.generate())
  end

  test "a turn with no retained content cancels — a no-capture plane is terminal" do
    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)
    # No `store_content`: the blocks exist, their payloads do not, which is
    # what a deployment that never opted into capture looks like.
    TreeCorpus.seed_and_derive()
    [turn_id | _rest] = Eligibility.eligible_turn_ids()

    assert {:cancel, :content_unavailable} = perform(turn_id)
  end

  test "a healthy pass fingerprints and anchors" do
    Application.put_env(:ixway, Ixway.Intel, embedder: IntelStubEmbedder)
    TreeCorpus.seed_and_derive(store_content: true)
    [turn_id | _rest] = Eligibility.eligible_turn_ids()

    assert :ok = perform(turn_id)
    assert Repo.get_by(FingerprintedTurn, turn_id: turn_id)
  end
end
