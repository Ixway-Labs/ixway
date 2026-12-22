defmodule Ixway.LocalInference.Resource do
  @moduledoc false
  use Ecto.Schema

  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Gateway.Qualification.Contract

  @primary_key {:key, :string, autogenerate: false}
  schema "local_inference_resources" do
    belongs_to :approved_by, Ixway.Accounts.User, type: :binary_id
    field :generation, :integer, default: 1
    field :owner_node, :string
    field :boot_id, :string
    field :lease_id, :binary_id
    field :state, :string, default: "closed"
    field :payload, :map
    field :fenced_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
  @doc "Current declared endpoint membership; no engine or database request."
  @spec membership(String.t()) :: String.t()
  def membership(key) do
    Registry.backends()
    |> Enum.filter(&(Backend.capacity_key(&1) == key))
    |> Enum.sort_by(& &1.id)
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :base_url,
        :dialect,
        :engine,
        :provider,
        :transport_provider,
        :location,
        :models,
        :resource_group,
        :resource_authority,
        :max_parallel,
        :provider_options,
        :auth,
        :credentials,
        :codex_account_id,
        :subscription
      ])
    )
    |> Contract.digest()
  end
end
