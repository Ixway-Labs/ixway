defmodule Ixway.Routing.Intelligence.Outcome do
  @moduledoc "Append-only System One outcome evidence."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "system_one_outcomes" do
    field :campaign_id, :binary_id
    field :request_id, :binary_id
    field :unit_key, :string
    field :unit_kind, :string
    field :outcome, :string
    field :source, :string
    field :rubric, :string
    field :evidence_ref, :string
    field :actor_id, :binary_id
    field :inserted_at, :utc_datetime_usec
  end
end
