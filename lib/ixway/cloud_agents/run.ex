defmodule Ixway.CloudAgents.Run do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: false}
  schema "cloud_agent_runs" do
    belongs_to :connection, Ixway.CloudAgents.Connection, type: :binary_id
    field :connection_revision, :integer
    field :session_id, :binary_id, redact: true
    field :state, :string
    field :remote_status, :string
    field :run_id, :string
    field :event_cursor, :string
    field :prompt, :binary, redact: true
    field :usage, :map
    field :reason, :string
    field :cancel_requested_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Binds the prompt’s encryption context to its run ID."
  @spec prompt_context(id :: String.t()) :: String.t()
  def prompt_context(id), do: "ixway/cloud_agents/pilot/prompt/" <> id

  @doc "Maps a provider status to the persisted run state, treating other states as ongoing."
  @spec state_for(status :: String.t()) :: String.t()
  def state_for("FINISHED"), do: "finished"
  def state_for("ERROR"), do: "failed"
  def state_for("CANCELLED"), do: "cancelled"
  def state_for("EXPIRED"), do: "expired"
  def state_for(_active), do: "running"
end
