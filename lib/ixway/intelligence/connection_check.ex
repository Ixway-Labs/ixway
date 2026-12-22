defmodule Ixway.Intelligence.ConnectionCheck do
  @moduledoc """
  Latest synthetic compatibility result for a named source and feature on this
  installation. Contains no operator identity, credentials, prompts or replies.
  The opaque runtime ID identifies only the gateway VM that ran the check.
  The attempt fences late results after an explicitly requested second check.
  """
  use Ecto.Schema

  @primary_key false
  schema "intelligence_connection_checks" do
    field :source, :string, primary_key: true
    field :feature, :string, primary_key: true
    field :revision, :string
    field :runtime_id, Ecto.UUID
    field :attempt_id, Ecto.UUID
    field :state, :string
    field :reason, :string
    field :checked_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}
end
