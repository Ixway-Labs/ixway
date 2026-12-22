defmodule Ixway.Repo.Migrations.LabeledCallsAnchorManyCallsToOneLabel do
  @moduledoc """
  ADR-0037: ADR-0033's split, at call grain — the tier it was never applied to.

  `call_insights.tool_call_id` could only ever hold one call, so a memo hit
  moved the label off whichever call held it before. On one real deployment
  10,702 selected calls collapse to 10,488 distinct digests, and the 214-call
  difference read as unlabeled permanently. The anchoring moves to its own
  table, one row per call, many calls to one label.
  """

  use Ecto.Migration

  def up do
    create table(:labeled_calls, primary_key: false) do
      add :id, :binary_id, primary_key: true

      # CASCADE, not SET NULL, as at turn and session grain: an anchor to a
      # tool_call that no longer exists is not a fact worth keeping. Reingest
      # drops the row and the next labeling pass re-anchors by digest hash,
      # at zero backend calls.
      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :delete_all),
        null: false

      add :call_insight_id,
          references(:call_insights, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # One label per call. The reverse is deliberately many.
    create unique_index(:labeled_calls, [:tool_call_id])
    create index(:labeled_calls, [:call_insight_id])

    # Carry the existing anchors across verbatim. Calls whose label was moved
    # off them re-anchor on the next `mix ixway.extract` — every one a
    # memo hit, no backend calls.
    execute """
    INSERT INTO labeled_calls (id, tool_call_id, call_insight_id, inserted_at)
    SELECT gen_random_uuid(), ci.tool_call_id, ci.id, now()
    FROM call_insights ci
    WHERE ci.tool_call_id IS NOT NULL
    """

    # Both dropped, and for one reason: each named exactly one of the N calls
    # a label describes. `tool_use_id` was documented as the re-pairing hint
    # for reingest, but re-pairing is what the digest hash does — no
    # production reader ever consulted the column, and keeping a second,
    # equally-wrong anchor beside the one being removed is how this defect
    # arrived at turn grain (ADR-0033).
    alter table(:call_insights) do
      remove :tool_call_id
      remove :tool_use_id
    end
  end

  def down do
    alter table(:call_insights) do
      add :tool_call_id, references(:tool_calls, type: :binary_id, on_delete: :nilify_all)
      add :tool_use_id, :text
    end

    create index(:call_insights, [:tool_call_id], where: "tool_call_id IS NOT NULL")

    # Reinstating a one-anchor column from many: keep the earliest, which the
    # pre-split code would have settled on last only by accident. Lossy by
    # nature — the old shape could not hold this — and `tool_use_id` comes
    # back from whichever call is kept, since the label never held its own.
    execute """
    UPDATE call_insights ci
    SET tool_call_id = lc.tool_call_id, tool_use_id = t.tool_use_id
    FROM (
      SELECT DISTINCT ON (call_insight_id) call_insight_id, tool_call_id
      FROM labeled_calls
      ORDER BY call_insight_id, inserted_at, tool_call_id
    ) lc
    JOIN tool_calls t ON t.id = lc.tool_call_id
    WHERE lc.call_insight_id = ci.id
    """

    drop table(:labeled_calls)
  end
end
