defmodule Ixway.Repo.Migrations.EnableHotFindingsUpdates do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @cache "gateway_requests_findings_cache_brin"
  @waste "gateway_requests_findings_waste_brin"
  @old_cache "gateway_requests_cache_miss_class_index"
  @old_waste "gateway_requests_waste_index"
  @waste_predicate "((replay_tokens > 0) OR (interrupted_output_tokens > 0))"

  def up do
    # Summarizing indexes permit HOT updates of findings. Include the waste
    # values themselves: a time-only partial BRIN made sparse window reads
    # substantially more expensive in the paired full-schema experiment.
    ensure_index(@cache, "brin", ["requested_at", "cache_miss_class"])
    ensure_index(@waste, "brin", ["requested_at", "replay_tokens", "interrupted_output_tokens"])

    # No heap rewrite. Old full pages acquire space through normal maintenance.
    execute "ALTER TABLE gateway_requests SET (fillfactor = 80)"
    flush()
    drop_index(@old_cache)
    drop_index(@old_waste)
  end

  def down do
    # Keep working read indexes throughout rollback too.
    ensure_index(@old_cache, "btree", ["requested_at", "cache_miss_class"])
    ensure_index(@old_waste, "btree", ["requested_at"], @waste_predicate)
    execute "ALTER TABLE gateway_requests SET (fillfactor = 100)"
    flush()
    drop_index(@cache)
    drop_index(@waste)
  end

  defp ensure_index(name, method, columns, predicate \\ nil) do
    case index_state(name) do
      nil ->
        create_index(name, method, columns, predicate)

      [false | _state] ->
        # A cancelled concurrent build can leave an invalid index. Merely
        # using IF NOT EXISTS would silently keep that unusable remnant.
        drop_index(name)
        create_index(name, method, columns, predicate)

      _state ->
        :ok
    end

    options = if method == "brin", do: ~w(pages_per_range=1 autosummarize=on), else: []
    expected = [true, true, false, method, columns, predicate, Enum.sort(options)]

    unless index_state(name) == expected,
      do: raise("Refusing unexpected or unusable findings index: #{name}")
  end

  defp create_index(name, method, columns, predicate) do
    options = if method == "brin", do: " WITH (pages_per_range = 1, autosummarize = on)", else: ""
    condition = if predicate, do: " WHERE " <> predicate, else: ""

    execute "CREATE INDEX CONCURRENTLY #{name} ON gateway_requests USING #{method} (#{Enum.join(columns, ", ")})#{options}#{condition}"
    flush()
  end

  defp drop_index(name) do
    execute "DROP INDEX CONCURRENTLY IF EXISTS #{name}"
    flush()
  end

  defp index_state(name) do
    rows =
      repo().query!(
        """
        SELECT i.indisvalid, i.indisready, i.indisunique, am.amname,
               ARRAY(SELECT pg_get_indexdef(i.indexrelid, n, true)
                     FROM generate_series(1, i.indnatts) n),
               pg_get_expr(i.indpred, i.indrelid),
               ARRAY(SELECT unnest(c.reloptions) ORDER BY 1)
        FROM pg_index i
        JOIN pg_class c ON c.oid = i.indexrelid
        JOIN pg_class t ON t.oid = i.indrelid
        JOIN pg_am am ON am.oid = c.relam
        WHERE i.indrelid = 'gateway_requests'::regclass
          AND c.relnamespace = t.relnamespace AND c.relname = $1
        """,
        [name]
      ).rows

    case rows do
      [] -> nil
      [state] -> state
    end
  end
end
