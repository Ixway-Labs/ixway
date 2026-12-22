defmodule Ixway.Repo.Migrations.CompressBodiesWithLz4 do
  @moduledoc """
  Stores captured bodies and block content with lz4 rather than pglz.

  Postgres compresses a large value on the backend that inserts it, and the
  observation writer inserts one captured request body — hundreds of
  kilobytes, most of it the conversation replayed — for every settled request.
  Measured on captures from a load test, pglz spent 6.6 ms a body and lz4
  1.3 ms, for values 28% larger (ADR-0143). On the settlement path that is
  the right trade; reads decompress faster too.

  Only new values change. Existing rows keep pglz, which Postgres reads
  either way, so there is no rewrite and the lock is a catalog update.

  `SET COMPRESSION` exists from Postgres 14 and lz4 only in a server built
  with it. Anywhere else this leaves the column as it was and says so, rather
  than failing a deployment over a storage optimization.
  """

  use Ecto.Migration

  @columns [
    {"raw_captures", "request_body"},
    {"raw_captures", "response_body"},
    {"raw_captures", "forwarded_body"},
    {"content_blocks", "content"}
  ]

  def up do
    for {table, column} <- @columns, do: execute(set_compression(table, column, "lz4"))
  end

  def down do
    for {table, column} <- @columns, do: execute(set_compression(table, column, "default"))
  end

  defp set_compression(table, column, method) do
    """
    DO $$
    BEGIN
      IF current_setting('server_version_num')::int >= 140000 THEN
        EXECUTE 'ALTER TABLE #{table} ALTER COLUMN #{column} SET COMPRESSION #{method}';
      ELSE
        RAISE NOTICE 'Postgres before 14: #{table}.#{column} keeps its compression';
      END IF;
    EXCEPTION WHEN feature_not_supported THEN
      RAISE NOTICE 'lz4 unavailable on this server: #{table}.#{column} keeps its compression';
    END
    $$
    """
  end
end
