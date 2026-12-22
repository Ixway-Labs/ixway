defmodule Ixway.Billing.Document do
  @moduledoc "Immutable financial proposal; state transitions have separate append-only events."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @type t :: %__MODULE__{}

  schema "billing_documents" do
    field :scope_id, :binary_id
    field :kind, :string
    field :subject, :string
    field :body, :map
    field :revision, :string
    field :state, :string, default: "proposed"
    field :proposed_by, :string
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
