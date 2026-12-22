defmodule Ixway.Efficiency.Type do
  @moduledoc "Persisted efficiency type; written through `Ixway.Efficiency` (ADR-0201)."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @type t :: %__MODULE__{}
  schema "efficiency_types" do
    field :type_id, :string
    field :type_version, :string
    field :definition_hash, :string
    field :definition, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
