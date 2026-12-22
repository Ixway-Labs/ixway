defmodule Ixway.Repo.Migrations.CreateFlameTree do
  use Ecto.Migration

  # The accretion tree, materialized.
  #
  # ## The invariant, and why it holds by construction
  #
  #     total == self + sum(children.total)      for every node
  #     root.total == sum of live attributions   for the session
  #
  # The second is the load-bearing claim: the flame graph is a complete account
  # of the session's attributed tokens, not a sample of it. It holds because
  # tree building drains a **consumption pool** — every live attribution row is
  # either claimed by exactly one structural node or falls into an explicit
  # `overhead` residual. Nothing can be silently dropped, because dropping is
  # not a representable outcome.
  #
  # That also settles where excluded requests go. A request excluded from the
  # thread (a compaction, an interrupted stream) still holds attributed tokens;
  # if exclusion meant disappearance the root total would quietly be short by
  # exactly those. Instead its rows land in the residual, and "excluded"
  # becomes a *derived* count — rows no node consumed — rather than a list
  # someone has to remember to update.
  #
  # ## sort_key
  #
  # A materialized path of zero-padded indexes (`0002.0001.0007`). One indexed
  # string column yields ordering, ancestry and depth at once, and it is stable
  # across rebuilds — so an open detail panel or a zoom level survives
  # re-ingestion, which row ids would not.

  def change do
    create table(:flame_nodes, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      add :parent_id, references(:flame_nodes, type: :binary_id, on_delete: :delete_all)

      add :sort_key, :text, null: false
      add :depth, :integer, null: false
      add :kind, :text, null: false
      add :name, :text, null: false

      # `self` is the single source of truth for width; `total` is denormalized
      # convenience, recomputed on every rebuild rather than maintained.
      add :self_tokens, :bigint, null: false, default: 0
      add :total_tokens, :bigint, null: false, default: 0

      # The dominant provenance among this node's own attributions, so the UI
      # can desaturate an estimate without a second query.
      add :method, :text

      # What this node points at, for the detail panel. Content is never
      # inlined: the panel fetches on demand, and a block may have no payload
      # at all under a no-capture policy.
      add :ref_kind, :text
      add :ref_id, :text

      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:flame_nodes, [:session_id, :sort_key])
    create index(:flame_nodes, [:session_id, :depth])
    create index(:flame_nodes, [:parent_id], where: "parent_id IS NOT NULL")

    create constraint(:flame_nodes, :flame_nodes_self_non_negative, check: "self_tokens >= 0")

    create constraint(:flame_nodes, :flame_nodes_kind_known,
             check: """
             kind IN ('session', 'agent', 'turn', 'message', 'block', 'overhead')
             """
           )

    alter table(:sessions) do
      add :tree_built_at, :utc_datetime_usec
      add :tree_total_tokens, :bigint
    end
  end
end
