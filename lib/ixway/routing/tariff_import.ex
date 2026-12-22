defmodule Ixway.Routing.TariffImport do
  @moduledoc "Immutable normalized tariff snapshots; no credentials or response bodies."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "routing_tariff_imports" do
    field :source, :string
    field :digest, :string
    field :document, :map
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
