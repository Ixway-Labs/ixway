defmodule Ixway.Observe.Routing.Escalation.Judgment do
  @moduledoc """
  A claimed answer judgment, completed once. Pending rows expose abandoned
  claims rather than silently charging again. No ask, answer or judge prose
  is retained here. The source distinguishes offline evidence from live state.
  """
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}

  schema "escalation_judgments" do
    field :request_id, Ecto.UUID
    field :session_id, :string
    field :intent, :string
    field :generation, :string
    field :source, :string
    field :verdict, :string, default: "pending"
    field :reason, :string
    field :judge_request_id, Ecto.UUID
    field :latency_ms, :integer
    field :input_hash, :string
    field :judged_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
