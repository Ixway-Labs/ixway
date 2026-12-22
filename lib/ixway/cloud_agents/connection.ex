defmodule Ixway.CloudAgents.Connection do
  @moduledoc """
  The standalone owner's approved repository, starting revision and model for Cloud Agents.

  Runs record the connection revision at approval. Dispatch rechecks that
  revision before using the encrypted credential. Read the connection
  through `Ixway.CloudAgents.view/1` for a summary without the credential.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "cloud_agent_connections" do
    belongs_to :owner, Ixway.Accounts.User, type: :binary_id
    belongs_to :project, Ixway.Execution.Project, type: :binary_id
    field :provider_user_id, :integer
    field :repository, :string
    field :starting_ref, :string
    field :model, :string
    field :credential, :binary, redact: true
    field :revision, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end

  @typedoc "A stored connection, including the project and owner that authorized it."
  @type t :: %__MODULE__{}

  @doc "Returns the encryption context reserved for the pilot’s provider credential."
  @spec credential_context() :: String.t()
  def credential_context, do: "ixway/cloud_agents/pilot/credential"
end
