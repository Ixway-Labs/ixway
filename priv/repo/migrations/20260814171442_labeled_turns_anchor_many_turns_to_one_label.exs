defmodule Ixway.Repo.Migrations.LabeledTurnsAnchorManyTurnsToOneLabel do
  @moduledoc """
  ADR-0033: the label describes content, the anchor names a turn.

  `turn_insights.turn_id` could only ever hold one turn, so a memo hit moved
  the label off whichever turn held it before. The anchoring moves to its own
  table, one row per turn, many turns to one label.
  """

  use Ecto.Migration

  def up do
    create table(:labeled_turns, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # CASCADE, not SET NULL: an anchor to a message that no longer exists
      # is not a fact worth keeping. Reingest drops the row and the next
      # labeling pass re-anchors by digest hash, at zero backend calls.
      add :turn_id, references(:messages, type: :binary_id, on_delete: :delete_all), null: false

      add :turn_insight_id,
          references(:turn_insights, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # One label per turn. The reverse is deliberately many.
    create unique_index(:labeled_turns, [:turn_id])
    create index(:labeled_turns, [:turn_insight_id])

    # Carry the existing anchors across verbatim. Turns whose label was moved
    # off them re-anchor on the next `mix ixway.extract` — every one a memo
    # hit, no backend calls.
    execute """
    INSERT INTO labeled_turns (id, turn_id, turn_insight_id, inserted_at)
    SELECT gen_random_uuid(), ti.turn_id, ti.id, now()
    FROM turn_insights ti
    WHERE ti.turn_id IS NOT NULL
    """

    # Dropped rather than left in place: two sources of truth for the anchor
    # is how the defect arrived.
    alter table(:turn_insights) do
      remove :turn_id
    end
  end

  def down do
    alter table(:turn_insights) do
      add :turn_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:turn_insights, [:turn_id], where: "turn_id IS NOT NULL")

    # Reinstating a one-anchor column from many: keep the earliest, which is
    # the anchor the pre-ADR-0033 code would have settled on last only by
    # accident. Lossy by nature — the old shape could not hold this.
    execute """
    UPDATE turn_insights ti
    SET turn_id = lt.turn_id
    FROM (
      SELECT DISTINCT ON (turn_insight_id) turn_insight_id, turn_id
      FROM labeled_turns
      ORDER BY turn_insight_id, inserted_at, turn_id
    ) lt
    WHERE lt.turn_insight_id = ti.id
    """

    drop table(:labeled_turns)
  end
end
