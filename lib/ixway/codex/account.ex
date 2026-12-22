defmodule Ixway.Codex.Account do
  @moduledoc "Encrypted Codex account identity and fenced background synchronization state."
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  @derive {Inspect, except: [:credentials]}
  schema "codex_accounts" do
    field :label, :string
    field :contributor_user_id, :binary_id
    field :withdrawn_at, :utc_datetime_usec
    field :provider_account_id, :string
    field :state, :string, default: "pending"
    field :revision, :integer, default: 1
    field :credentials, :binary, redact: true
    field :token_expires_at, :integer
    field :policy, :map
    field :quota, :map, default: %{}
    field :reset_policy, :map, default: %{}
    field :reset_attempt, :map, default: %{}
    field :checked_at, :integer
    field :available_models, {:array, :string}, default: []
    field :models_checked_at, :integer
    field :claim, :binary_id
    field :claim_until, :integer
    field :claim_stage, :string
    field :last_sync_error, :map, default: %{}
    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}
end
