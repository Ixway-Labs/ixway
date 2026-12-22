defmodule Ixway.Repo.Migrations.IndexServedItemLookup do
  use Ecto.Migration

  # The prefix graph finds the request that produced a referenced output
  # item by the item's id. A GIN index over the ids each response returned,
  # partial to Responses rows that recorded any, the only rows an
  # `item_reference` can name. Written once at settlement and never
  # updated, so it costs inserts and not HOT updates. Built concurrently,
  # under the same advisory-lock and validity checks as
  # 20261216160100_index_served_response_lookup.
  @disable_ddl_transaction true
  @disable_migration_lock true
  @name :gateway_requests_served_item_lookup
  @version 20_261_217_183_100

  def up do
    repo().checkout(
      fn ->
        [[locked?]] = repo().query!("SELECT pg_try_advisory_lock($1::bigint)", [@version]).rows

        unless locked?,
          do: raise("Another migrator is building #{@name}. Retry after it finishes.")

        try do
          case status() do
            # A cancelled concurrent build leaves the expected index invalid.
            # Remove only that remnant, then build with ordinary writes enabled.
            [[false]] -> drop(lookup_index())
            _ -> :ok
          end

          create_if_not_exists lookup_index()
          flush()

          unless status() == [[true]],
            do: raise("Refusing a different or unusable index at #{@name}")
        after
          repo().query!("SELECT pg_advisory_unlock($1::bigint)", [@version])
        end
      end,
      timeout: :infinity
    )
  end

  def down, do: drop_if_exists(lookup_index())

  defp lookup_index do
    index(:gateway_requests, [:served_item_ids],
      name: @name,
      using: "GIN",
      where: "served_item_ids IS NOT NULL AND ingress_dialect = 'responses'",
      concurrently: true
    )
  end

  defp status do
    repo().query!(
      """
      SELECT i.indisvalid AND i.indisready
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      JOIN pg_am a ON a.oid = c.relam
      WHERE i.indexrelid = to_regclass($1) AND i.indrelid = 'gateway_requests'::regclass
        AND a.amname = 'gin' AND NOT i.indisunique AND i.indnatts = 1
        AND pg_get_indexdef(i.indexrelid, 1, true) = 'served_item_ids'
        AND pg_get_expr(i.indpred, i.indrelid, true) =
            'served_item_ids IS NOT NULL AND ingress_dialect::text = ''responses''::text'
      """,
      [Atom.to_string(@name)]
    ).rows
  end
end
