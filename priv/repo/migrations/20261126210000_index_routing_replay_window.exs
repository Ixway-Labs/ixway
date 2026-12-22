defmodule Ixway.Repo.Migrations.IndexRoutingReplayWindow do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true
  @name :gateway_requests_replay_intent_window
  @version 20_261_126_210_000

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
            [[false]] -> drop(replay_index())
            _ -> :ok
          end

          create_if_not_exists replay_index()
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

  def down, do: drop_if_exists(replay_index())

  defp replay_index do
    index(:gateway_requests, ["(routing_decision->>'intent')", "requested_at DESC", "id DESC"],
      name: @name,
      where: "routing_decision->'selected'->>'backend' IS NOT NULL",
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
        AND a.amname = 'btree' AND NOT i.indisunique AND i.indnatts = 3
        AND i.indoption::text = '0 3 3'
        AND pg_get_indexdef(i.indexrelid, 1, true) = '(routing_decision ->> ''intent''::text)'
        AND pg_get_indexdef(i.indexrelid, 2, true) = 'requested_at'
        AND pg_get_indexdef(i.indexrelid, 3, true) = 'id'
        AND pg_get_expr(i.indpred, i.indrelid, true) =
            '((routing_decision -> ''selected''::text) ->> ''backend''::text) IS NOT NULL'
      """,
      [Atom.to_string(@name)]
    ).rows
  end
end
