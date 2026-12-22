defmodule Ixway.Repo.Migrations.PartitionRawCapturesByDay do
  @moduledoc """
  Partitions `raw_captures` by the day a capture was written (ADR-0146), so
  retention drops a day of bodies instead of deleting them a thousand rows at
  a time.

  Nothing is copied. The table as it stands becomes the `raw_captures_history`
  partition, bounded above by the start of tomorrow — its CHECK constraint is
  validated first, so attaching it needs no second scan — and a default
  partition catches any row no day partition covers. The first week of day
  partitions is created here; `Ixway.Observe.CapturePartitions` keeps a week
  ahead from the daily retention sweep, and moves rows out of the default
  into a partition it creates, so a capture write never depends on that
  having run.

  The primary key becomes `(id, inserted_at)`, because a partitioned table's
  unique indexes must include its partition key, and the request index stops
  being unique for the same reason. One capture per request is the ledger's
  idempotency, not this index's: a duplicate envelope never reaches the
  capture write.
  """

  use Ecto.Migration

  @first_week 7

  def up do
    cutover = Date.add(Date.utc_today(), 1)

    execute("ALTER TABLE raw_captures RENAME TO raw_captures_history")
    execute("ALTER INDEX raw_captures_pkey RENAME TO raw_captures_history_pkey")

    # Unique on the request alone, which a partition's index cannot be: the
    # parent's non-unique index is built on it when it is attached.
    execute("DROP INDEX raw_captures_gateway_request_id_index")

    # Column compression carries to every partition from the parent; the
    # clause exists from Postgres 14, as lz4 does (ADR-0143).
    execute("""
    DO $$
    BEGIN
      IF current_setting('server_version_num')::int >= 140000 THEN
        EXECUTE 'CREATE TABLE raw_captures (LIKE raw_captures_history INCLUDING DEFAULTS INCLUDING STORAGE INCLUDING COMPRESSION) PARTITION BY RANGE (inserted_at)';
      ELSE
        EXECUTE 'CREATE TABLE raw_captures (LIKE raw_captures_history INCLUDING DEFAULTS INCLUDING STORAGE) PARTITION BY RANGE (inserted_at)';
      END IF;
    END
    $$
    """)

    execute("ALTER TABLE raw_captures ADD PRIMARY KEY (id, inserted_at)")

    execute(
      "CREATE INDEX raw_captures_gateway_request_id_index ON raw_captures (gateway_request_id)"
    )

    execute("""
    ALTER TABLE raw_captures
      ADD CONSTRAINT raw_captures_gateway_request_id_partitioned_fkey
      FOREIGN KEY (gateway_request_id) REFERENCES gateway_requests(id) ON DELETE CASCADE
    """)

    execute("""
    ALTER TABLE raw_captures_history
      ADD CONSTRAINT raw_captures_history_bound CHECK (inserted_at < '#{cutover}') NOT VALID
    """)

    execute("ALTER TABLE raw_captures_history VALIDATE CONSTRAINT raw_captures_history_bound")

    # The partition's key has to be the parent's, and a table has one.
    execute("ALTER TABLE raw_captures_history DROP CONSTRAINT raw_captures_history_pkey")
    execute("ALTER TABLE raw_captures_history ADD PRIMARY KEY (id, inserted_at)")

    execute("""
    ALTER TABLE raw_captures
      ATTACH PARTITION raw_captures_history FOR VALUES FROM (MINVALUE) TO ('#{cutover}')
    """)

    execute("CREATE TABLE raw_captures_default PARTITION OF raw_captures DEFAULT")

    for offset <- 0..(@first_week - 1) do
      day = Date.add(cutover, offset)

      execute("""
      CREATE TABLE raw_captures_p#{Calendar.strftime(day, "%Y%m%d")} PARTITION OF raw_captures
        FOR VALUES FROM ('#{day}') TO ('#{Date.add(day, 1)}')
      """)
    end
  end

  def down do
    execute("""
    CREATE TABLE raw_captures_flat
      (LIKE raw_captures INCLUDING DEFAULTS INCLUDING STORAGE INCLUDING COMPRESSION)
    """)

    execute("INSERT INTO raw_captures_flat SELECT * FROM raw_captures")
    execute("DROP TABLE raw_captures")
    execute("ALTER TABLE raw_captures_flat RENAME TO raw_captures")
    execute("ALTER TABLE raw_captures ADD PRIMARY KEY (id)")

    execute(
      "CREATE UNIQUE INDEX raw_captures_gateway_request_id_index ON raw_captures (gateway_request_id)"
    )

    execute("""
    ALTER TABLE raw_captures
      ADD CONSTRAINT raw_captures_gateway_request_id_fkey
      FOREIGN KEY (gateway_request_id) REFERENCES gateway_requests(id) ON DELETE CASCADE
    """)
  end
end
