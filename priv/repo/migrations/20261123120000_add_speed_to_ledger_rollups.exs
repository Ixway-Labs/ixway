defmodule Ixway.Repo.Migrations.AddSpeedToLedgerRollups do
  @moduledoc """
  Adds additive speed counters to the hour × model × backend ledger buckets,
  so a model's long-run first-byte time and output rate survive the
  fifteen-minute rolling window and raw-row retention.

  Only successful, uninterrupted, non-probe, non-cache-served requests with
  ordered timestamps count (`Ixway.Latency.Sample`). Streaming requests add
  first-byte time; those that also report output tokens and spent time
  generating add tokens and generation seconds. Non-streaming requests add
  total duration.

  Nothing is backfilled here, for the reason `AddRefusedToRollups` gives: the
  writer only starts counting once the release that knows these columns runs.
  Buckets written before that read zero samples, which the baseline reads as
  no evidence, never as zero speed, until the rollups are rebuilt (Settings →
  Operations → Rebuild rollups, or `mix ixway.rollups.rebuild`).
  """

  use Ecto.Migration

  def change do
    alter table(:ledger_rollups) do
      add :stream_speed_rows, :bigint, null: false, default: 0
      add :stream_first_byte_ms, :float, null: false, default: 0.0
      add :throughput_rows, :bigint, null: false, default: 0
      add :throughput_tokens, :bigint, null: false, default: 0
      add :throughput_seconds, :float, null: false, default: 0.0
      add :unary_speed_rows, :bigint, null: false, default: 0
      add :unary_duration_ms, :float, null: false, default: 0.0
    end
  end
end
