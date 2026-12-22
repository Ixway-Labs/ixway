defmodule Ixway.Repo.Migrations.CreateToolCalls do
  use Ecto.Migration

  # The tool-call layer the accretion schema reserved columns for: one row
  # per tool_use id in an agent's accreted thread, pairing the call with the
  # result that answered it.
  #
  # Everything here is metadata computed from bytes in hand at accretion —
  # wire ids, hashes, an error flag — never the payload, so the layer works in
  # a deployment that retains nothing and survives a retention sweep intact.
  # `prompt_sha256` is the spawn-verification anchor for the same reason: a
  # hash of an Agent/Task call's `input.prompt` can be compared against the
  # child's first user text block's `text_sha256` without either side's
  # content being stored.
  def change do
    create table(:tool_calls, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      # The agent whose thread carries the call. Deleting the agent deletes
      # the row, which is what keeps `Accretion.reset/1` a complete mirror —
      # the partial-backfill trap — without that module growing a third table
      # to remember.
      add :agent_id, references(:agents, type: :binary_id, on_delete: :delete_all), null: false

      # The wire id (`toolu_…`). Unique per agent, not globally — global
      # uniqueness is an assumption nothing guarantees, and scoping to the
      # agent costs nothing.
      add :tool_use_id, :text, null: false

      add :tool_name, :text

      # The two halves. Either can land first — the use replays in the same
      # request history as its result, but accretion is order-independent and
      # an abandoned branch can leave a use with no result forever.
      add :use_message_id, references(:messages, type: :binary_id, on_delete: :nilify_all)

      # No on_delete: blocks are shared, and deleting a referenced one must
      # fail loudly rather than orphan the pairing (same rule as
      # message_blocks).
      add :use_block_hash, references(:content_blocks, column: :hash, type: :binary)

      add :result_message_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :result_block_hash, references(:content_blocks, column: :hash, type: :binary)

      # NULL until a result arrives; the wire also sends `is_error: null` for
      # success, so only an explicit `true` becomes true.
      add :is_error, :boolean

      # sha256 of `input.prompt` when it is a string — written for every such
      # call, read by spawn linking.
      add :prompt_sha256, :binary

      # The agent this call spawned, when linking found one. The inverse of
      # `agents.spawning_tool_use_id`, and the edge the flame tree nests a
      # subagent's subtree under.
      add :spawned_agent_id, references(:agents, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:tool_calls, [:agent_id, :tool_use_id])
    create index(:tool_calls, [:session_id])
    create index(:tool_calls, [:use_block_hash], where: "use_block_hash IS NOT NULL")
    create index(:tool_calls, [:result_block_hash], where: "result_block_hash IS NOT NULL")

    create index(:tool_calls, [:spawned_agent_id], where: "spawned_agent_id IS NOT NULL")
  end
end
