defmodule Ixway.Operability.WebhookEndpoint do
  @moduledoc "A configured destination and its budget/rate threshold percentages."
  use Ecto.Schema
  import Ecto.Changeset

  alias Ixway.Security.CredentialEnv

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "webhook_endpoints" do
    field :name, :string
    field :url, :string
    field :secret_env, :string
    field :enabled, :boolean, default: true
    field :thresholds, {:array, :integer}, default: [50, 80, 100]
    timestamps(type: :utc_datetime)
  end

  @doc "Validates the destination, optional secret reference and threshold percentages."
  @spec changeset(endpoint :: t(), attrs :: map()) :: Ecto.Changeset.t()
  def changeset(endpoint, attrs) do
    endpoint
    |> cast(attrs, [:name, :url, :secret_env, :enabled, :thresholds])
    |> validate_required([:name, :url, :thresholds])
    |> validate_format(:url, ~r/^https?:\/\//)
    |> validate_change(:thresholds, fn :thresholds, values ->
      if values != [] and Enum.all?(values, &(is_integer(&1) and &1 > 0 and &1 <= 100)),
        do: [],
        else: [thresholds: "must contain percentages from 1 through 100"]
    end)
    |> validate_change(:secret_env, fn :secret_env, name ->
      case CredentialEnv.validate(name) do
        :ok -> []
        {:error, reason} -> [secret_env: CredentialEnv.message(name, reason)]
      end
    end)
    |> unique_constraint(:name)
  end
end
