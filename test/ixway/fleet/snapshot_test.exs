defmodule Ixway.Fleet.SnapshotTest do
  use Ixway.DataCase, async: true
  alias Ixway.Batches.{Batch, Item, Worker}
  alias Ixway.Fleet.Snapshot
  alias Ixway.Gateway.Keys

  test "batch work separates future, due, running and retiring without reading payloads" do
    now = DateTime.utc_now(:second)
    {key_changeset, _token} = Keys.prepare_key(%{name: "fleet-batch-test"})
    key = Repo.insert!(key_changeset)

    batch =
      Repo.insert!(%Batch{
        key_id: key.id,
        idempotency_key: Ecto.UUID.generate(),
        digest: "digest",
        expires_at: DateTime.add(now, 3600)
      })

    for {state, offset} <- [{"pending", -5}, {"pending", 120}, {"running", 0}, {"completed", 0}] do
      job = %{} |> Worker.new() |> Oban.insert!()

      Repo.insert!(%Item{
        batch_id: batch.id,
        custom_id: Ecto.UUID.generate(),
        position: offset,
        state: state,
        requested_model: "auto",
        job_id: job.id,
        scheduled_at: DateTime.add(now, offset)
      })
    end

    snapshot = Snapshot.batches(now)
    assert %{ready: 1, scheduled: 1, running: 1, retiring: 0} = snapshot
    assert snapshot.oldest_ms >= 0
    Repo.update_all(from(b in Batch, where: b.id == ^batch.id), set: [cancelled_at: now])
    assert %{ready: 0, scheduled: 0, running: 1, retiring: 2} = Snapshot.batches(now)
  end
end
