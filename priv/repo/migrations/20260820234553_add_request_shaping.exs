defmodule Ixway.Repo.Migrations.AddRequestShaping do
  @moduledoc """
  Request shaping (`Ixway.Shape`): what arm each request was on,
  what shaping did to it, and — only when the bytes changed — the body that
  actually went upstream.

  Columns, not a JSONB bag, for the arm and the outcome: the audit groups a
  derived session by arm to check stickiness, and a grouped column has to
  be a column. The detail map carries the changed blocks (address, family,
  bytes before and after), which the savings measurement reads per
  block and nothing aggregates over yet.

  `forwarded_body` sits beside `request_body` on the capture rather than
  replacing it: identity, block hashing and the prefix chain operate on the
  client's bytes, and recording only what went up would break every shaped
  session's chain at the turn shaping began. NULL means the wire carried
  `request_body` byte for byte.

  Nothing is backfilled. Rows settled before this migration carry NULL in
  all three columns, which is the honest value — they were never on an arm.
  """

  use Ecto.Migration

  def change do
    alter table(:gateway_requests) do
      # shape | passthrough; NULL before shaping existed.
      add :shape_arm, :text
      # passthrough | no_spans | unchanged | shaped | scan_error | timeout |
      # failed | breaker_open | translation_unapplied.
      add :shape_outcome, :text
      add :shape_detail, :map
    end

    alter table(:raw_captures) do
      add :forwarded_body, :binary
    end

    # The audit walks shaped sessions; the passthrough majority is never the
    # question, so the index covers only the arm that is.
    create index(:gateway_requests, [:derived_session_id],
             where: "shape_arm = 'shape'",
             name: :gateway_requests_shaped_sessions_index
           )
  end
end
