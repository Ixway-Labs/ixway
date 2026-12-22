defmodule Ixway.Repo.Migrations.ChunkCaptureBodies do
  @moduledoc """
  Stores captured request bodies as content-addressed chunks (ADR-0144).

  `capture_chunks` holds each distinct chunk once, lz4-compressed like the
  bodies it replaces (ADR-0143), with the day it was last referenced — the
  whole of what `Retention.sweep_capture_chunks/1` needs to collect it,
  hence the index. `raw_captures` gains the ordered chunk list, the body's
  size and its SHA-256; `request_body` stays for the rows written before
  this and is NULL on chunked ones, so nothing is rewritten.
  """

  use Ecto.Migration

  def up do
    create table(:capture_chunks, primary_key: false) do
      add :hash, :binary, primary_key: true
      add :bytes, :binary, null: false
      add :byte_len, :integer, null: false
      add :last_referenced_on, :date, null: false
    end

    create index(:capture_chunks, [:last_referenced_on])

    # The same guarded form as `CompressBodiesWithLz4`: Postgres 14+ with lz4,
    # or the column keeps the server's default.
    execute("""
    DO $$
    BEGIN
      IF current_setting('server_version_num')::int >= 140000 THEN
        EXECUTE 'ALTER TABLE capture_chunks ALTER COLUMN bytes SET COMPRESSION lz4';
      END IF;
    EXCEPTION WHEN feature_not_supported THEN
      RAISE NOTICE 'lz4 unavailable on this server: capture_chunks.bytes keeps its compression';
    END
    $$
    """)

    alter table(:raw_captures) do
      add :request_chunks, {:array, :binary}
      add :request_bytes, :integer
      add :request_sha256, :binary
    end
  end

  def down do
    alter table(:raw_captures) do
      remove :request_sha256
      remove :request_bytes
      remove :request_chunks
    end

    drop table(:capture_chunks)
  end
end
