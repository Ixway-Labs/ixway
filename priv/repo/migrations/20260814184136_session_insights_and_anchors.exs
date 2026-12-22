defmodule Ixway.Repo.Migrations.SessionInsightsAndAnchors do
  @moduledoc """
  ADR-0034: the session tier, with ADR-0033's label/anchor split repeated one
  grain up — on one real deployment 111 of 235 sessions shared a content key,
  so a single `session_id` column on the label would move on every memo hit
  and read those sessions as unlabeled.
  """

  use Ecto.Migration

  def change do
    create table(:session_insights, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :session_key_hash, :binary, null: false

      # The two fields that earn free prose: no closed vocabulary expresses
      # what a particular session was actually for.
      add :purpose, :text, null: false
      add :narrative, :text

      # Closed, versioned axes. Activity and domain reuse the turn taxonomy
      # unchanged — a session whose vocabulary differs from its turns' cannot
      # be rolled up against them.
      add :primary_activity, :text, null: false
      add :primary_domain, :text, null: false
      add :archetype, :text, null: false
      add :outcome, :text, null: false
      add :keywords, {:array, :text}, null: false, default: []

      # What the model actually saw. Honesty, not decoration: a summary
      # written from 60 of 1,418 turns must say so.
      add :turns_seen, :integer, null: false, default: 0
      add :turns_total, :integer, null: false, default: 0
      add :turns_labeled, :integer, null: false, default: 0
      add :truncated, :boolean, null: false, default: false
      # The `delivered` gate's input: work products a detector proved.
      add :hard_products, :integer, null: false, default: 0

      # Unit of measurement, per row.
      add :model_id, :text, null: false
      add :backend_id, :text, null: false
      add :taxonomy_version, :text, null: false
      add :session_taxonomy_version, :text, null: false
      add :digest_version, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:session_insights, [:session_key_hash])

    create table(:labeled_sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      add :session_insight_id,
          references(:session_insights, type: :binary_id, on_delete: :delete_all),
          null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # One current label per session. The reverse is deliberately many.
    create unique_index(:labeled_sessions, [:session_id])
    create index(:labeled_sessions, [:session_insight_id])
  end
end
