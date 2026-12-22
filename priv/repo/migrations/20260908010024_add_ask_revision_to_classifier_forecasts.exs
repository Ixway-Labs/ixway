defmodule Ixway.Repo.Migrations.AddAskRevisionToClassifierForecasts do
  @moduledoc """
  ADR-0089's correction: the projection of the ask is the fourth input to a
  judge call, and it had no revision.

  `classifier_forecasts` keyed a forecast by prompt, card and model, so a
  rewritten document was a new forecast by construction. The projection was
  not in that key — a corrected projector would have read forecasts made
  under the old one as current, and the three zeros the first offline read
  produced would have been reused as evidence of the classifier rather than
  superseded as evidence of the defect.

  So `ask_revision` joins the unique key. Existing rows default to `ask@1`,
  the implicit revision of every forecast made before the scaffolding strip
  existed; the default is then dropped, because a writer that does not state
  a revision is not entitled to a silent one.

  This changes the unique conflict target, so it is a contract migration:
  stop older application nodes and forecast tasks before running it. An old
  writer names the former five-column target and cannot participate in a
  mixed-version rollout once multiple ask revisions are valid.
  """

  use Ecto.Migration

  def up do
    alter table(:classifier_forecasts) do
      add :ask_revision, :text, null: false, default: "ask@1"
    end

    execute "ALTER TABLE classifier_forecasts ALTER COLUMN ask_revision DROP DEFAULT"

    drop unique_index(
           :classifier_forecasts,
           [:session_id, :intent, :prompt_revision, :card_revision, :model],
           name: :classifier_forecasts_key_index
         )

    create unique_index(
             :classifier_forecasts,
             [:session_id, :intent, :prompt_revision, :card_revision, :model, :ask_revision],
             name: :classifier_forecasts_key_index
           )
  end

  def down do
    # Different ask revisions are intentionally distinct forecasts. Dropping
    # the column, or restoring the old unique key, can merge legitimate rows
    # and makes rollback depend on deleting evidence. Keep the additive schema
    # forward; the prior application release ignores this column.
    raise """
    AddAskRevisionToClassifierForecasts is irreversible after deployment: classifier_forecasts
    may contain more than one ask_revision for the former unique key. Roll back application code
    while retaining this additive column and index, or perform an explicitly approved data repair.
    """
  end
end
