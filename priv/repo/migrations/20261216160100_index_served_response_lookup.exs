defmodule Ixway.Repo.Migrations.IndexServedResponseLookup do
  use Ecto.Migration

  # The prefix graph finds a Responses continuation's parent by the
  # response id it names, on the same virtual key. Partial to Responses rows
  # that recorded a provider response id, the only rows a
  # `previous_response_id` can name. Written once at settlement and never
  # updated, so it costs inserts and not HOT updates. Built concurrently,
  # under the same advisory-lock and validity checks as
  # 20261126210000_index_routing_replay_window.
  @disable_ddl_transaction true
  @disable_migration_lock true
  @name :gateway_requests_served_response_lookup
  @version 20_261_216_160_100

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
    index(:gateway_requests, [:virtual_key_id, :served_response_id],
      name: @name,
      where: "served_response_id IS NOT NULL AND ingress_dialect = 'responses'",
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
        AND a.amname = 'btree' AND NOT i.indisunique AND i.indnatts = 2
        AND pg_get_indexdef(i.indexrelid, 1, true) = 'virtual_key_id'
        AND pg_get_indexdef(i.indexrelid, 2, true) = 'served_response_id'
        AND pg_get_expr(i.indpred, i.indrelid, true) =
            'served_response_id IS NOT NULL AND ingress_dialect::text = ''responses''::text'
      """,
      [Atom.to_string(@name)]
    ).rows
  end
end
