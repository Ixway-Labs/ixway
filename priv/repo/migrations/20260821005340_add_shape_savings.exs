defmodule Ixway.Repo.Migrations.AddShapeSavings do
  @moduledoc """
  Savings measurement (`Ixway.Observe.ShapeSavings`): what request
  shaping saved on each shaped row, derived off the settlement path.

  Three row-level totals, so the insight views and the audit can aggregate
  without unpacking JSON: tokens saved (Σ before − after over the shaped
  blocks), how that figure was obtained (`measured` by `count_tokens`
  differencing, `estimated` by the chars-per-token rule, or
  `mixed`), and the tier-aware dollar figure — NULL when the row is unpriced
  or the price table has no rate for the tier. The per-block figures are
  written back into `shape_detail["blocks"]`, which settlement already owns.

  Nothing is backfilled; the deriver fills these for every shaped row it
  visits, and `mix ixway.reingest` reaches history.

  The `token_measurements` memo changes in two ways. Its `content_hash` is
  no longer a foreign key to `content_blocks`: the memo now holds **both
  forms of a shaped block**, keyed by the SHA-256
  of the block's wire bytes — the shaper's own identity for a block — and the
  shaped form is not a content block; nothing joined through that key, and
  ADR-0028's rows keep pointing at content blocks exactly as before. And it
  admits one more protocol, `anchor`: the count of the one-word anchor body
  under a model, keyed by the hash of that body. ADR-0028's mix task counts
  the anchor once per run; a derive job is one request, so without memoizing
  it every shaped request would spend an anchor call forever.
  """

  use Ecto.Migration

  def up do
    alter table(:gateway_requests) do
      add :shape_tokens_saved, :integer
      # measured | estimated | mixed
      add :shape_savings_method, :text
      add :shape_usd_saved, :decimal
    end

    drop constraint(:token_measurements, "token_measurements_content_hash_fkey")
    drop constraint(:token_measurements, :token_measurements_protocol_known)

    create constraint(:token_measurements, :token_measurements_protocol_known,
             check: "protocol IN ('isolated', 'isolated-failed', 'anchor')"
           )
  end

  def down do
    # Only rows that point at a content block can live under the foreign key.
    execute """
    DELETE FROM token_measurements m
    WHERE m.protocol = 'anchor'
       OR NOT EXISTS (SELECT 1 FROM content_blocks c WHERE c.hash = m.content_hash)
    """

    drop constraint(:token_measurements, :token_measurements_protocol_known)

    create constraint(:token_measurements, :token_measurements_protocol_known,
             check: "protocol IN ('isolated', 'isolated-failed')"
           )

    alter table(:token_measurements) do
      modify :content_hash, references(:content_blocks, column: :hash, type: :binary)
    end

    alter table(:gateway_requests) do
      remove :shape_tokens_saved
      remove :shape_savings_method
      remove :shape_usd_saved
    end
  end
end
