defmodule Ixway.Repo.Migrations.AddBlockDirection do
  use Ecto.Migration

  # Output-side blocks: what the model produced, alongside what it was sent.
  #
  # ## Why one table and not two
  #
  # A response block and its replayed copy in the next request's history are
  # **the same content**. Hashing them identically — same section, same
  # `assistant` role — makes that literal rather than a coincidence, and it is
  # what lets the flame tree's consumption pool claim an output attribution
  # with the message node built from the *following* request's history.
  #
  # So the response walks into the same `content_blocks`, and `request_blocks`
  # gains a direction rather than growing a sibling table. The prefix walk
  # filters to `input`, which is what its partial index now says.
  #
  # ## What this does not change
  #
  # Output attribution needs the assembled response, which only exists where
  # capture was retained. Identity for the *input* side is still derived
  # at settlement from bytes in hand and is unaffected — so a no-capture
  # deployment keeps its prefix graph, its accretion, and its input
  # attribution, and simply has no block-level breakdown of what came back.
  # That is a smaller loss than it sounds: `output_tokens` is still billed,
  # still recorded, and still in every spend total.

  def change do
    alter table(:request_blocks) do
      add :direction, :text, null: false, default: "input"
    end

    create constraint(:request_blocks, :request_blocks_direction_known,
             check: "direction IN ('input', 'output')"
           )

    # Position is per direction: a request's first prompt block and its first
    # response block are both position 0, and they are different rows.
    execute(
      "ALTER TABLE request_blocks DROP CONSTRAINT request_blocks_pkey",
      "ALTER TABLE request_blocks ADD PRIMARY KEY (gateway_request_id, position)"
    )

    execute(
      "ALTER TABLE request_blocks ADD PRIMARY KEY (gateway_request_id, direction, position)",
      "SELECT 1"
    )

    # The prefix walk compares what was SENT. An output block is not part of
    # the prompt this request paid for, and letting one into the sequence
    # would make every response look like a context change.
    drop index(:request_blocks, [:gateway_request_id, :position],
           name: :request_blocks_prefix_walk_idx
         )

    create index(:request_blocks, [:gateway_request_id, :position],
             name: :request_blocks_prefix_walk_idx,
             include: [:block_hash],
             where: "prefix_visible AND direction = 'input'"
           )

    create index(:request_blocks, [:gateway_request_id, :direction])
  end
end
