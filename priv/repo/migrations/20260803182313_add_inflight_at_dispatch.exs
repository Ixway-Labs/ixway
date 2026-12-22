defmodule Ixway.Repo.Migrations.AddInflightAtDispatch do
  use Ecto.Migration

  # How many requests this node already had outstanding against the chosen
  # backend at the moment this one was dispatched.
  #
  # Paired with the TTFT already on the same row, this is the displacement-cost
  # dataset: what a request costs the requests queued behind it. It is nearly
  # free now and unrecoverable later — nothing else in the ledger records the
  # depth a request faced on arrival, so it cannot be reconstructed
  # afterwards. Every request served without it is a permanent hole in the
  # data the latency predictor wants.
  #
  # Nullable on purpose: rows written before this column existed genuinely do
  # not know, and a zero would be a lie that reads as "the backend was idle".
  def change do
    alter table(:gateway_requests) do
      add :inflight_at_dispatch, :integer
    end
  end
end
