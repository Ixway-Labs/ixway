defmodule Ixway.Observe.ObservedModel do
  @moduledoc """
  One `(backend_id, model)` pair a client asked for and a `fail_open` key
  default served (ADR-0083 decision 3).

  A log row, not a declaration. It carries no capability class and never
  gains one: `Ixway.Observe.ObservedModels` reads these into
  `Ixway.Gateway.Capability` as `provenance: :observed, class: nil`, and the
  operator's `declared_capabilities` remains the only thing that classifies a
  model. `/v1/models` is unchanged for the same reason (ADR-0059 — the
  catalogue is the operator's declaration, not a log).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "observed_models" do
    field :backend_id, :string
    field :model, :string
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :request_count, :integer

    timestamps(type: :utc_datetime_usec)
  end
end
