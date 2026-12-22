defmodule Ixway.Repo.Migrations.ConsolidateAttributionIndexes do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    create index(:token_attributions, [:gateway_request_id, :superseded_by, :direction],
             name: :token_attributions_request_state_idx,
             concurrently: true
           )

    create index(:token_attributions, [:block_hash, :superseded_by, :agent_id],
             name: :token_attributions_block_agent_state_idx,
             concurrently: true
           )

    flush()

    old_bytes =
      index_bytes(
        ~w(token_attributions_gateway_request_id_index
      token_attributions_block_hash_index token_attributions_live_idx token_attributions_live_pair_idx)
      )

    new_bytes =
      index_bytes(
        ~w(token_attributions_request_state_idx token_attributions_block_agent_state_idx)
      )

    # Superseded history makes the full state keys wider and less deduplicable.
    # Retain the old shape when the measured storage benefit is absent.
    if new_bytes < old_bytes do
      drop_old()
    else
      drop_new()

      execute "DO $$ BEGIN RAISE NOTICE 'Attribution index consolidation skipped: existing indexes use fewer bytes'; END $$;"
    end
  end

  def down do
    create_if_not_exists index(:token_attributions, [:gateway_request_id], concurrently: true)
    create_if_not_exists index(:token_attributions, [:block_hash], concurrently: true)

    create_if_not_exists index(:token_attributions, [:gateway_request_id, :direction],
                           name: :token_attributions_live_idx,
                           where: "superseded_by IS NULL",
                           concurrently: true
                         )

    create_if_not_exists index(:token_attributions, [:block_hash, :agent_id],
                           name: :token_attributions_live_pair_idx,
                           where: "superseded_by IS NULL",
                           concurrently: true
                         )

    drop_new()
  end

  defp index_bytes(names) do
    [[bytes]] =
      repo().query!(
        "SELECT coalesce(sum(pg_relation_size(oid)),0)::bigint FROM pg_class WHERE relname = ANY($1::text[])",
        [names]
      ).rows

    bytes
  end

  defp drop_new do
    drop_if_exists index(:token_attributions, [:gateway_request_id, :superseded_by, :direction],
                     name: :token_attributions_request_state_idx,
                     concurrently: true
                   )

    drop_if_exists index(:token_attributions, [:block_hash, :superseded_by, :agent_id],
                     name: :token_attributions_block_agent_state_idx,
                     concurrently: true
                   )
  end

  defp drop_old do
    drop index(:token_attributions, [:gateway_request_id], concurrently: true)
    drop index(:token_attributions, [:block_hash], concurrently: true)

    drop index(:token_attributions, [:gateway_request_id, :direction],
           name: :token_attributions_live_idx,
           concurrently: true
         )

    drop index(:token_attributions, [:block_hash, :agent_id],
           name: :token_attributions_live_pair_idx,
           concurrently: true
         )
  end
end
