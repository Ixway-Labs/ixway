defmodule Ixway.Repo.Migrations.CreateAccretion do
  use Ecto.Migration

  # The accretion tree's rows: agents, messages, turns.
  #
  # ## Why accretion instead of per-request nesting
  #
  # Every request replays its whole history, so nesting messages under the
  # request that sent them repeats each one under every later call — O(n²)
  # nodes over a session. Accretion stores each unique message once — O(n) —
  # and maps 1:1 onto per-turn delta attribution. Measured on the reference
  # corpus: 26 main-agent message positions collapse to 10 rows, 34 subagent
  # positions to 11.
  #
  # ## The thread is a tree, and content forces it
  #
  # Three requests extend the same parent, and one child's block sequence is
  # absent from the others entirely — so no candidate-ordering policy could
  # linearize them. Messages therefore accrete against **the prefix parent's**
  # thread, not against a per-agent pool: a per-agent pool silently consumes
  # rows belonging to an abandoned branch, and the corpus then measures 8 rows
  # where the correct answer is 10.

  def change do
    create table(:agents, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      # NULL for the main loop, which asserts no agent id — its identity is the
      # session plus the absence of one.
      add :agent_key, :text
      add :kind, :text, null: false

      # Which Agent/Task tool_use created this agent, and how sure we are.
      # `temporal` means we matched on time alone and could be wrong, which is
      # why the confidence is stored rather than the edge alone.
      add :spawning_tool_use_id, :text
      add :spawn_confidence, :text
      add :spawn_method, :text

      add :first_seen_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agents, [:session_id, :agent_key],
             name: :agents_session_key_idx,
             nulls_distinct: false
           )

    create constraint(:agents, :agents_spawn_confidence_known,
             check: """
             spawn_confidence IS NULL OR spawn_confidence IN
               ('verified', 'inferred', 'temporal')
             """
           )

    create table(:messages, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :agent_id, references(:agents, type: :binary_id, on_delete: :delete_all), null: false

      # sha256 over role and the message's PREFIX-VISIBLE block hashes, joined
      # with a pinned encoding (see Ixway.Observe.Accretion). Deliberately not
      # unique: the same content genuinely recurs on different branches, and
      # minting a second row is what keeps those branches distinct.
      add :identity, :binary, null: false

      add :role, :text, null: false
      add :seq, :integer, null: false

      # Self-referential: a boundary message opens its own turn. Assigned in
      # one pass at row creation rather than by walking to a root — measurably
      # identical on every row of the corpus, and far cheaper.
      add :turn_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :turn_boundary, :boolean, null: false, default: false

      add :first_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :nilify_all)

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:messages, [:agent_id, :seq])
    create index(:messages, [:identity])
    create index(:messages, [:turn_id], where: "turn_id IS NOT NULL")

    create table(:message_blocks, primary_key: false) do
      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :position, :integer, primary_key: true

      # No on_delete: blocks are shared, and deleting a referenced one must
      # fail loudly rather than orphan the thread.
      add :block_hash, references(:content_blocks, column: :hash, type: :binary), null: false
      add :prefix_visible, :boolean, null: false, default: true
    end

    create index(:message_blocks, [:block_hash])

    # The ordered message rows that made up ONE request's thread.
    #
    # This is what makes the pool branch-scoped rather than per-agent. A
    # request inherits its prefix parent's thread — this exact list — and a
    # per-agent query cannot express that: on a tree, the agent's rows include
    # branches this request never saw, and consuming from them silently merges
    # the branches. Measured, that is 8 main-agent rows where the answer is 10.
    #
    # It is also precisely the consumption pool the flame tree needs, so it is
    # not bookkeeping added for one caller.
    create table(:request_messages, primary_key: false) do
      add :gateway_request_id,
          references(:gateway_requests, type: :binary_id, on_delete: :delete_all),
          primary_key: true

      add :position, :integer, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false
    end

    create index(:request_messages, [:message_id])

    alter table(:gateway_requests) do
      add :derived_agent_id, references(:agents, type: :binary_id, on_delete: :nilify_all)
      add :accreted_at, :utc_datetime_usec
    end

    create index(:gateway_requests, [:derived_agent_id, :requested_at],
             where: "derived_agent_id IS NOT NULL"
           )
  end
end
