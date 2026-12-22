defmodule Ixway.Billing.Event do
  @moduledoc "Append-only financial approval and lifecycle evidence."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @type t :: %__MODULE__{}
  schema "billing_events" do
    belongs_to :document, Ixway.Billing.Document
    field :action, :string
    field :actor, :string
    field :authority_mode, :string
    field :revision, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
