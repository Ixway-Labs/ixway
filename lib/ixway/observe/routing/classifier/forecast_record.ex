defmodule Ixway.Observe.Routing.Classifier.ForecastRecord do
  @moduledoc """
  The `classifier_forecasts` row — one offline forecast, produced once for a
  session under one prompt, card, judge and projection (ADR-0091 decision 1,
  with ADR-0089's correction adding the fourth).

  Deliberately not a `belongs_to` anywhere. `session_id` is the
  client-asserted key the decision carries, not a `sessions.id`, and
  `judge_request_id` names a ledger row that may not have committed when this
  was written. Both are plain columns, joined at read time by
  `Ixway.Observe.Routing.Classifier.Forecasts`.

  The sibling of `Ixway.Observe.RoutingFeedbackRecord`: evaluation data,
  keyed by revision, read by `Ixway.Observe.Routing.Eval` and by nothing on
  the request path.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "classifier_forecasts" do
    field :session_id, :string
    field :intent, :string
    field :prompt_revision, :string
    field :card_revision, :string
    field :model, :string
    field :ask_revision, :string
    field :p_solve, :float
    field :judge_request_id, Ecto.UUID
    field :forecast_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
