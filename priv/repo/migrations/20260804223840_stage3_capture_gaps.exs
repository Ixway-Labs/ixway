defmodule Ixway.Repo.Migrations.Stage3CaptureGaps do
  @moduledoc """
  Per-request facts spend reporting needs that nothing was recording.

  Every column here is capture-intrinsic — knowable only while the request is
  in hand — so a deployment that ships without them cannot backfill them
  later. That is the same trap a price table without a time dimension falls
  into, and the reason these land before any code that reads them rather
  than with it.

  * `account_uuid` / `device_id` — spend reporting promises "spend by key/**user**".
    Claude Code asserts both inside `metadata.user_id` on every request; they
    were parsed for a session id and otherwise discarded, and with raw capture
    off by default in production the body is gone too.
  * `cost_row_ids` / `cost_line_items` — the counterfactual half already
    records which price rows produced its number. The *actual* half did not,
    so "auditable end to end" was half-audited: re-derivable only by the
    convention that price rows are append-only, and unable to distinguish "the
    table changed" from "we computed it wrong".
  * `baseline_unpriced` — a nil `saving_usd` silently drops out of every
    savings sum. Whether the *baseline* was unpriced lived only inside a JSONB
    blob no aggregate reads, so a partial total rendered as a total.
  * `upstream_credential_fp` — under `client_passthrough` the caller's own
    credential bills an upstream account we otherwise have no record of, which
    makes invoice reconciliation unjoinable. A fingerprint, never the value,
    because captured headers are scrubbed.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      add :account_uuid, :text
      add :device_id, :text
      add :cost_row_ids, {:array, :binary_id}
      add :cost_line_items, :map
      add :baseline_unpriced, :boolean, null: false, default: false
      add :upstream_credential_fp, :text
    end

    # Spend-by-user is a windowed aggregate, same shape as the existing
    # virtual-key index.
    create index(:gateway_requests, [:account_uuid, :requested_at],
             where: "account_uuid IS NOT NULL"
           )

    # Partial savings totals must be findable, not just avoidable.
    create index(:gateway_requests, [:requested_at],
             where: "baseline_unpriced",
             name: :gateway_requests_baseline_unpriced_idx
           )
  end
end
