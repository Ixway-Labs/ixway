defmodule Ixway.Subscriptions.Observation do
  @moduledoc "Latest sanitized allowance observation, durably bound to a configured credential owner."
  use Ecto.Schema
  @primary_key {:backend_id, :string, autogenerate: false}
  schema "subscription_quotas" do
    field :identity, :string, primary_key: true
    field :quota, :map, default: %{}
    field :observed_at, :integer, default: 0
    field :blocked_until, :integer, default: 0
  end

  @type t :: %__MODULE__{}
end
