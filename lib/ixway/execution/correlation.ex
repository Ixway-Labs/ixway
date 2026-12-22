defmodule Ixway.Execution.Correlation do
  @moduledoc "An exact or trace-context join from a gateway ledger row to an application span."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "gateway_request_correlations" do
    belongs_to :project, Ixway.Execution.Project
    field :gateway_request_id, :binary_id
    field :trace_id, :binary
    field :span_id, :binary
    field :method, :string
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
