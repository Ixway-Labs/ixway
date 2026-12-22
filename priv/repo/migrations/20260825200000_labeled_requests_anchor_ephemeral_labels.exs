defmodule Ixway.Repo.Migrations.LabeledRequestsAnchorEphemeralLabels do
  @moduledoc """
  The ephemeral tier's anchor (ADR-0073).

  ADR-0031 said "only the label persists", and the ephemeral tier shipped
  doing exactly that — which turned out to mean the label was written,
  memoized, durable, and **unreadable**: every read path over `turn_insights`
  in `Ixway.Observe.Extract.Insights` joins through `labeled_turns.turn_id`,
  and a deployment that retains nothing has no `messages` row to anchor to.
  On one real deployment three labels were reachable from nothing, and
  indistinguishable from the 641 rows ADR-0035's superseded history had
  already left unanchored.

  A `gateway_requests` row exists whatever retention says — it is the ledger,
  and it carries the key, the derived session, the model, the tokens and the
  cost. So the anchor hangs off the request that closed the turn. The row is
  a pairing, not content: it reconstructs no prompt, and pairing is exactly
  what ADR-0031 keeps in its metadata-only tier.

  One row per request, not per turn: a turn spanning a tool loop is closed by
  every request in the *next* turn, so several requests legitimately point at
  one label. Readers count `distinct turn_insight_id` within a session
  accordingly.
  """

  use Ecto.Migration

  def change do
    create table(:labeled_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # CASCADE at both ends, as at every other grain: an anchor to a request
      # or a label that no longer exists is not a fact worth keeping, and the
      # next time those bytes pass the gateway the tier re-anchors for free.
      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          null: false

      add :turn_insight_id,
          references(:turn_insights, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:labeled_requests, [:gateway_request_id])
    create index(:labeled_requests, [:turn_insight_id])
  end
end
