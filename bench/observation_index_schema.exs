# MIX_ENV=test MIX_TEST_DATABASE_PREFIX=ixway_index_probe_ mix run --no-start \
#   bench/observation_index_schema.exs --output tmp/index-schema.json
# Only pg_catalog metadata is read. The application and its queues never start.
true = Mix.env() == :test
nil = Process.whereis(Ixway.Supervisor)
{[output: output], [], []} = OptionParser.parse(System.argv(), strict: [output: :string])
prefix = System.fetch_env!("MIX_TEST_DATABASE_PREFIX")
true = String.starts_with?(prefix, "ixway_index_probe_")
true = Ixway.Repo.config()[:database] == prefix <> (System.get_env("MIX_TEST_PARTITION") || "")
{:ok, _} = Application.ensure_all_started(:ecto_sql)
{:ok, _} = Ixway.Repo.start_link(pool: DBConnection.ConnectionPool, pool_size: 1)

{:ok, schema} =
  Ixway.Repo.transaction(fn ->
    Ixway.Repo.query!("SET TRANSACTION READ ONLY", [], log: false)
    Ixway.Repo.query!("SET LOCAL statement_timeout = '5s'", [], log: false)

    columns =
      Ixway.Repo.query!(
        """
        SELECT a.attname, format_type(a.atttypid,a.atttypmod), a.attnotnull,
               pg_get_expr(d.adbin,d.adrelid), a.attgenerated::text
        FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid
        JOIN pg_namespace n ON n.oid=c.relnamespace
        LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
        WHERE n.nspname='public' AND c.relname='gateway_requests' AND a.attnum>0 AND NOT a.attisdropped
        ORDER BY a.attnum
        """,
        [], log: false).rows

    indexes =
      Ixway.Repo.query!(
        """
        SELECT c.relname, pg_get_indexdef(i.indexrelid), i.indisvalid
        FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid
        WHERE i.indrelid='gateway_requests'::regclass ORDER BY c.relname
        """,
        [], log: false).rows

    %{
      columns: columns,
      indexes: indexes,
      scope: "Published schema metadata from an isolated fixture database; no request data"
    }
  end)

{revision, 0} = System.cmd("git", ["rev-parse", "HEAD"])
{dirty, 0} = System.cmd("git", ["status", "--porcelain"])

schema =
  Map.put(schema, :provenance, %{
    source_revision: String.trim(revision),
    source_dirty: dirty != ""
  })

File.mkdir_p!(Path.dirname(output))
File.write!(output, Jason.encode!(schema, pretty: true))

IO.puts(
  "Fixture schema exported: #{length(schema.columns)} columns, #{length(schema.indexes)} indexes"
)
