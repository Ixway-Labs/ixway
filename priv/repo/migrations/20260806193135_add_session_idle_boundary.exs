defmodule Ixway.Repo.Migrations.AddSessionIdleBoundary do
  use Ecto.Migration

  # A session bridges into whatever earlier session its asserted key
  # matches, forever, because `sessions_asserted_key_idx` allows at most one
  # row per `(virtual_key_id, asserted_key)` ever. That is correct for the
  # breaks the bridge exists for — a compaction, a subagent, a toolset change —
  # which happen seconds apart inside one live conversation. It is wrong for a
  # client that keeps asserting the same key for the life of a long-running
  # terminal: every conversation it ever has, `/clear`s and all, piles onto one
  # session that never stops growing (and, as reported, eventually blows
  # Postgres' 65,535-parameter limit reading its own tree).
  #
  # `closed_at` turns "at most one session per key, ever" into "at most one
  # *open* session per key at a time": `Identity.bridge_or_open/1` closes the
  # currently-open session and opens a fresh one when a request arrives well
  # past the open session's `last_seen_at`, and the partial unique index keeps
  # the race-safe insert-then-reread pattern `Identity.open/1` already uses —
  # it just now targets "no open session for this key" instead of "no session
  # for this key".
  def change do
    alter table(:sessions) do
      add :closed_at, :utc_datetime_usec
    end

    drop unique_index(:sessions, [:virtual_key_id, :asserted_key],
           name: :sessions_asserted_key_idx
         )

    create unique_index(:sessions, [:virtual_key_id, :asserted_key],
             where: "asserted_key IS NOT NULL AND closed_at IS NULL",
             name: :sessions_asserted_key_idx
           )
  end
end
