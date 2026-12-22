defmodule Ixway.Operability.WebhookDelivery do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "webhook_deliveries" do
    belongs_to :webhook_endpoint, Ixway.Operability.WebhookEndpoint, type: :binary_id
    belongs_to :virtual_key, Ixway.Gateway.Key, type: :binary_id
    field :kind, :string
    field :window, :string
    field :threshold, :integer
    field :payload, :map
    field :delivered_at, :utc_datetime
    field :attempts, :integer, default: 0
    field :last_error, :string
    timestamps(type: :utc_datetime)
  end
end
