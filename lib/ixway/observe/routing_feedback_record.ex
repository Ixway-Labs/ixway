defmodule Ixway.Observe.RoutingFeedbackRecord do
  @moduledoc """
  The `routing_feedback` row — one outcome a client asserted against one
  routing decision (ADR-0085 decision 5).

  Deliberately not a `belongs_to`: `decision_id` names an identity the
  gateway minted and recorded *inside* `gateway_requests.routing_decision`,
  not a primary key, and `virtual_key_id` is scope rather than ownership.
  Both are plain columns, matched at read time by
  `Ixway.Observe.RoutingFeedback.for_decisions/2`.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  schema "routing_feedback" do
    field :decision_id, Ecto.UUID
    field :virtual_key_id, Ecto.UUID
    field :outcome, :string
    field :label, :string
    field :comment, :string
    field :source_kind, :string
    field :idempotency_key, :string
    field :received_at, :utc_datetime_usec
    field :inserted_at, :utc_datetime_usec
  end
end
