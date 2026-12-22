defmodule Ixway.Operator.KeyInventory do
  @moduledoc """
  Read-only activity inventory for managing active and archived virtual keys.

  No recorded activity is not proof that a key is unused: a streaming request
  or queued observation may still arrive. Revoked identities are therefore
  archived in the management UI, never deleted from beneath the ledger.
  This projection does not participate in authentication or mutate key state.
  """
  alias Ixway.Repo

  @doc "IDs with retained request, session, feedback, batch, webhook or spend history."
  @spec history_ids() :: MapSet.t(String.t())
  def history_ids do
    # One indexed existence query, not a ledger count or an N+1 per key.
    %{rows: rows} =
      Repo.query!("""
      SELECT k.id::text FROM virtual_keys k
      WHERE EXISTS (SELECT 1 FROM gateway_requests r WHERE r.virtual_key_id = k.id)
         OR EXISTS (SELECT 1 FROM sessions s WHERE s.virtual_key_id = k.id)
         OR EXISTS (SELECT 1 FROM routing_feedback f WHERE f.virtual_key_id = k.id)
         OR EXISTS (SELECT 1 FROM inference_batches b WHERE b.key_id = k.id)
         OR EXISTS (SELECT 1 FROM webhook_deliveries w WHERE w.virtual_key_id = k.id)
         OR EXISTS (SELECT 1 FROM budget_spend_rollups b WHERE b.virtual_key_id = k.id)
         OR EXISTS (SELECT 1 FROM spend_rollups s WHERE s.dimension = 'key' AND s.dimension_value = k.id::text)
      """)

    MapSet.new(rows, fn [id] -> id end)
  end
end
