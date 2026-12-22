defmodule Ixway.Operator.KeyInventoryTest do
  use Ixway.DataCase, async: false

  alias Ixway.Batches.Batch
  alias Ixway.Gateway.Keys
  alias Ixway.Observe.{RoutingFeedbackRecord, Session}
  alias Ixway.Operability.{WebhookDelivery, WebhookEndpoint}
  alias Ixway.Operator.KeyInventory

  test "an archived identity without recorded activity is retained but not counted as history" do
    {:ok, key, _token} = Keys.create_key(%{name: "empty-archive"})
    {:ok, _key} = Keys.revoke_key(key.name)
    refute MapSet.member?(KeyInventory.history_ids(), key.id)
    assert Repo.get!(Ixway.Gateway.Key, key.id).status == "revoked"
  end

  test "session and batch records count even without a settled request" do
    now = DateTime.utc_now()
    {:ok, session_key, _token} = Keys.create_key(%{name: "session-history"})
    {:ok, batch_key, _token} = Keys.create_key(%{name: "batch-history"})

    Repo.insert!(%Session{
      id: Ecto.UUID.generate(),
      virtual_key_id: session_key.id,
      source: "asserted",
      started_at: now,
      last_seen_at: now
    })

    Repo.insert!(%Batch{
      key_id: batch_key.id,
      idempotency_key: "inventory",
      digest: "inventory",
      expires_at: DateTime.truncate(now, :second)
    })

    history = KeyInventory.history_ids()
    assert MapSet.member?(history, session_key.id)
    assert MapSet.member?(history, batch_key.id)
  end

  test "feedback and aggregate-only history are not mistaken for unused keys" do
    {:ok, feedback_key, _token} = Keys.create_key(%{name: "feedback-history"})
    {:ok, budget_key, _token} = Keys.create_key(%{name: "budget-history"})
    {:ok, spend_key, _token} = Keys.create_key(%{name: "spend-history"})
    now = DateTime.utc_now()

    Repo.insert!(%RoutingFeedbackRecord{
      virtual_key_id: feedback_key.id,
      decision_id: Ecto.UUID.generate(),
      outcome: "success",
      source_kind: "client",
      received_at: now,
      inserted_at: now
    })

    Repo.insert_all("budget_spend_rollups", [
      %{virtual_key_id: Ecto.UUID.dump!(budget_key.id), window_key: "all", micro_usd: 0}
    ])

    Repo.insert_all("spend_rollups", [
      %{
        bucket_start: DateTime.truncate(now, :second),
        dimension: "key",
        dimension_value: spend_key.id
      }
    ])

    history = KeyInventory.history_ids()
    for key <- [feedback_key, budget_key, spend_key], do: assert(MapSet.member?(history, key.id))
  end

  test "webhook-only activity remains discoverable" do
    {:ok, key, _token} = Keys.create_key(%{name: "webhook-history"})

    endpoint =
      Repo.insert!(%WebhookEndpoint{name: "inventory", url: "https://example.invalid/hook"})

    Repo.insert!(%WebhookDelivery{
      webhook_endpoint_id: endpoint.id,
      virtual_key_id: key.id,
      kind: "budget",
      window: "all",
      threshold: 100,
      payload: %{}
    })

    assert MapSet.member?(KeyInventory.history_ids(), key.id)
  end
end
