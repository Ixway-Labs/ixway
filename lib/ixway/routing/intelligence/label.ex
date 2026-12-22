defmodule Ixway.Routing.Intelligence.Label do
  @moduledoc "Append-only System One label evidence."
  use Ecto.Schema
  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "system_one_labels" do
    field :dataset_id, :binary_id
    field :judgment_id, :binary_id
    field :question, :string
    field :value, :integer
    field :source, :string
    field :rubric, :string
    field :evidence_ref, :string
    field :split, :string
    field :actor_id, :binary_id
    field :inserted_at, :utc_datetime_usec
  end
end
