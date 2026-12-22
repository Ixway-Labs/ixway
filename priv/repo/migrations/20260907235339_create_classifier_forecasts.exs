defmodule Ixway.Repo.Migrations.CreateClassifierForecasts do
  @moduledoc """
  ADR-0091 decision 1: a forecast the classifier never recorded, produced
  once per session by `mix ixway.classifier.forecast` so the evaluator can
  replay a strategy over decisions some other strategy ranked.

  Three things about this table are deliberate.

  `session_id` is **text**, not a `uuid` and not a foreign key to `sessions`.
  It is the client-asserted key the decision itself carries and the one the
  strategy's cache is keyed by (ADR-0089 decision 4, and the reasoning
  `Ixway.Observe.Routing.Classifier.Advisory` gives at length): across a
  derivation break the reconstructed id cannot promise the same value, so
  keying a forecast by the derived one would guarantee a miss.

  The unique key is `(session_id, intent, prompt_revision, card_revision,
  model)`. A changed prompt or card is a *new* key by construction, which is
  ADR-0089 decision 2's revision discipline applied to evaluation data: a
  forecast made under a card that has since been rewritten must stop matching
  the evaluation that reads it, rather than silently answering for text
  nobody wrote.

  `judge_request_id` is nullable and carries **no** foreign key to
  `gateway_requests`, for the reason `routing_feedback` gives: settlement
  batches, so the ledger row the loopback answered with may not have
  committed when the forecast is written. The evaluator joins it at read time
  and reports an unmatched or unpriced judge call as unpriced, never as free
  (ADR-0091 decision 4).

  Nothing on the request path reads this table.
  """

  use Ecto.Migration

  def change do
    create table(:classifier_forecasts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :session_id, :text, null: false
      add :intent, :text, null: false
      add :prompt_revision, :text, null: false
      add :card_revision, :text, null: false
      add :model, :text, null: false
      add :p_solve, :float, null: false
      add :judge_request_id, :uuid
      add :forecast_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(
             :classifier_forecasts,
             [:session_id, :intent, :prompt_revision, :card_revision, :model],
             name: :classifier_forecasts_key_index
           )
  end
end
