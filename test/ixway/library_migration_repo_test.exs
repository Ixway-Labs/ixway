defmodule Ixway.LibraryMigrationRepoTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.{Postgres, SQL.Sandbox}
  alias Ixway.Repo
  alias Ixway.Repo.Migrations.AddProductNews

  @news_version 20_261_116_010_000
  @news_migration Path.expand(
                    "../../priv/repo/migrations/20261116010000_add_product_news.exs",
                    __DIR__
                  )

  test "the shipped news migration uses the selected database and rolls library SQL back with host DDL" do
    database =
      String.slice(Repo.config()[:database], 0, 35) <>
        "_library_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    :ok = Postgres.storage_up(config)
    pool = start_supervised!({Repo, Keyword.merge(config, name: nil)})

    on_exit(fn ->
      if Process.alive?(pool), do: Supervisor.stop(pool)
      Ixway.DataCase.drop_database!(config)
    end)

    original =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!(
          "SELECT current_database(),library,version FROM phoenix_mountable_schema ORDER BY library"
        ).rows
      end)

    opts = [dynamic_repo: pool, log: false]
    migration = news_migration()

    # The host adds this index after Tayori's library migration. A relation
    # with the same name makes the actual shipped DDL fail inside its transaction.
    query(pool, "CREATE TABLE tayori_dismissals_entry_id_index (id integer)")

    assert_raise Postgrex.Error,
                 ~r/relation "tayori_dismissals_entry_id_index" already exists/,
                 fn ->
                   Ecto.Migrator.up(Repo, @news_version, migration, opts)
                 end

    assert [[^database, nil, nil, nil]] =
             query(pool, """
             SELECT current_database(), to_regclass('phoenix_mountable_schema')::text,
               to_regclass('tayori_entries')::text,
               to_regprocedure('ixway_installation_database_fresh(jsonb)')::text
             """)

    assert [] = query(pool, "SELECT version FROM schema_migrations")

    query(pool, "DROP TABLE tayori_dismissals_entry_id_index")
    assert :ok = Ecto.Migrator.up(Repo, @news_version, migration, opts)
    assert [[@news_version]] = query(pool, "SELECT version FROM schema_migrations")

    assert [["phoenix_mountable", 1], ["tayori", 2]] =
             query(pool, "SELECT library,version FROM phoenix_mountable_schema ORDER BY library")

    assert [[0]] = query(pool, "SELECT count(*) FROM tayori_entries")

    assert [["tayori_dismissals_entry_id_index", "tayori_deliveries_step_id_index"]] =
             query(pool, """
             SELECT to_regclass('tayori_dismissals_entry_id_index')::text,
               to_regclass('tayori_deliveries_step_id_index')::text
             """)

    assert original ==
             Sandbox.unboxed_run(Repo, fn ->
               Repo.query!(
                 "SELECT current_database(),library,version FROM phoenix_mountable_schema ORDER BY library"
               ).rows
             end)
  end

  defp news_migration do
    unless Code.ensure_loaded?(AddProductNews), do: Code.require_file(@news_migration)
    AddProductNews
  end

  defp query(pool, sql) do
    previous = Repo.put_dynamic_repo(pool)

    try do
      Repo.query!(sql).rows
    after
      Repo.put_dynamic_repo(previous)
    end
  end
end
