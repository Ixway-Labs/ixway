defmodule Ixway.Repo.Migrations.CreateRoutingFeedback do
  @moduledoc """
  ADR-0085 decision 5: an outcome recorded against the decision id every
  response already discloses in `x-ixway-decision-id`, by the virtual key
  that made the request.

  Two things about this table are deliberate.

  There is **no foreign key to `gateway_requests`**, and there is no
  `decision_id` column on the request side to point one at. Settlement
  batches, so the request a client is giving feedback on may not have
  committed yet; refusing an unmatched id at write time would refuse
  legitimate feedback and turn a race into a client error. The match is made
  at read time on `(decision_id, virtual_key_id)`, which is also what makes
  one key's feedback about another key's decision inert rather than an error.

  The unique index is **partial**, over `(virtual_key_id, idempotency_key)`
  where the key is present. A client that sends no idempotency key gets
  append-only behaviour; one that does gets a `200 duplicate` on a replay.
  Without the predicate, two feedback rows with no idempotency key would
  collide on `NULL`s in some engines and not in Postgres — the predicate says
  which we mean.

  The expression index on `gateway_requests` is what keeps the read-time join
  off a sequential scan of every request ever settled. It is created by the
  following migration because PostgreSQL concurrent indexes must run outside
  this table migration's transaction.
  """

  use Ecto.Migration

  def change do
    create table(:routing_feedback, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :decision_id, :uuid, null: false
      add :virtual_key_id, :uuid, null: false
      add :outcome, :string, null: false
      add :label, :string
      add :comment, :text
      add :source_kind, :string, null: false
      add :idempotency_key, :string
      add :received_at, :utc_datetime_usec, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:routing_feedback, [:decision_id])

    create unique_index(:routing_feedback, [:virtual_key_id, :idempotency_key],
             where: "idempotency_key IS NOT NULL",
             name: :routing_feedback_key_idempotency_index
           )
  end
end
