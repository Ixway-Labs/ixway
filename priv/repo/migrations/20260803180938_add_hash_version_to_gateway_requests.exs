defmodule Ixway.Repo.Migrations.AddHashVersionToGatewayRequests do
  use Ecto.Migration

  # Which encoding produced a row's `row_hash`.
  #
  # Without this, changing the canonical serialization makes every previously
  # written row fail verification and the auditor reports it as tampering —
  # collapsing the one distinction a tamper-evident ledger exists to make.
  # That already happened once in development, when the hash moved from
  # delimiter-joined to length-prefixed and the rows written before the change
  # began reporting as mismatches.
  #
  # Backfilled to 1 (the length-prefixed encoding) rather than 0: no shipped
  # release ever wrote the superseded encoding, and stamping rows with a
  # version they were not written under would be its own small lie. The
  # handful of development rows that predate the change stay unverifiable,
  # which is the honest outcome.
  def change do
    alter table(:gateway_requests) do
      add :hash_version, :smallint, null: false, default: 1
    end
  end
end
