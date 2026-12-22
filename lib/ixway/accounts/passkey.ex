defmodule Ixway.Accounts.Passkey do
  @moduledoc "One discoverable WebAuthn credential registered by a local account."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "account_passkeys" do
    belongs_to :user, Ixway.Accounts.User
    field :credential_id, :binary, redact: true
    field :public_key, WebauthnComponents.CoseKey, redact: true
    field :name, :string
    field :sign_count, :integer
    field :last_used_at, :utc_datetime
    timestamps(type: :utc_datetime, updated_at: false)
  end

  @type t :: %__MODULE__{}
end
