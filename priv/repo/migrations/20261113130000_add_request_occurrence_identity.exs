defmodule Ixway.Repo.Migrations.AddRequestOccurrenceIdentity do
  use Ecto.Migration

  # An occurrence is identified by (finding, request, kind, discriminator).
  # Existing rows are input positions whose discriminator is
  # "<position>:<lowercase hex block_hash>" (see `Ixway.Efficiency.Occurrence`).
  # Request-kind rows carry no position or block hash and add evidence and tier
  # measurement columns; missing measurements stay NULL, never 0.

  def up do
    alter table(:efficiency_occurrences) do
      add :kind, :text
      add :discriminator, :text, null: false, default: ""
      add :predecessor_request_id, :binary_id
      add :cold_tokens, :bigint
      add :cache_write_tokens, :bigint
      add :cache_read_tokens, :bigint
      add :cost_usd, :numeric
      add :cost_unpriced, :boolean, null: false, default: false
    end

    execute("""
    UPDATE efficiency_occurrences
    SET kind = 'input_position',
        discriminator = position::text || ':' || encode(block_hash, 'hex')
    """)

    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN kind SET NOT NULL")
    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN position DROP NOT NULL")
    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN block_hash DROP NOT NULL")
    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN stored_bytes DROP NOT NULL")

    create constraint(:efficiency_occurrences, :efficiency_occurrence_kind,
             check: "kind IN ('input_position', 'request')"
           )

    create constraint(:efficiency_occurrences, :efficiency_occurrence_shape,
             check:
               "(kind = 'input_position' AND position IS NOT NULL AND block_hash IS NOT NULL AND stored_bytes IS NOT NULL) OR " <>
                 "(kind = 'request' AND position IS NULL AND block_hash IS NULL)"
           )

    drop index(:efficiency_occurrences, [:finding_id, :request_id, :position, :block_hash],
           name: :efficiency_occurrence_identity
         )

    create unique_index(
             :efficiency_occurrences,
             [:finding_id, :request_id, :kind, :discriminator],
             name: :efficiency_occurrence_identity
           )
  end

  def down do
    drop index(:efficiency_occurrences, [:finding_id, :request_id, :kind, :discriminator],
           name: :efficiency_occurrence_identity
         )

    execute("DELETE FROM efficiency_occurrences WHERE kind = 'request'")

    drop constraint(:efficiency_occurrences, :efficiency_occurrence_shape)
    drop constraint(:efficiency_occurrences, :efficiency_occurrence_kind)

    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN position SET NOT NULL")
    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN block_hash SET NOT NULL")
    execute("ALTER TABLE efficiency_occurrences ALTER COLUMN stored_bytes SET NOT NULL")

    create unique_index(
             :efficiency_occurrences,
             [:finding_id, :request_id, :position, :block_hash],
             name: :efficiency_occurrence_identity
           )

    alter table(:efficiency_occurrences) do
      remove :cost_unpriced
      remove :cost_usd
      remove :cache_read_tokens
      remove :cache_write_tokens
      remove :cold_tokens
      remove :predecessor_request_id
      remove :discriminator
      remove :kind
    end
  end
end
