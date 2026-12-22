defmodule Ixway.Operator.Secret do
  @moduledoc "Encrypted operator credential persistence schema."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:name, :string, autogenerate: false}

  schema "operator_secrets" do
    field :purpose, :string
    # Redacted from inspect output: logs and crash reports never carry the
    # sealed credential or the material needed to open it.
    field :ciphertext, :binary, redact: true
    field :nonce, :binary, redact: true
    field :tag, :binary, redact: true
    field :encryption_key_id, :string
    belongs_to :updated_by, Ixway.Accounts.User, type: :binary_id
    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Validates the credential reference and its stored encryption fields."
  @spec changeset(secret :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def changeset(secret, attrs) do
    secret
    |> reference_changeset(attrs)
    |> cast(attrs, [:ciphertext, :nonce, :tag, :encryption_key_id, :updated_by_id])
    |> validate_required([:ciphertext, :nonce, :tag])
  end

  @doc "Checks the name and purpose independently of the encrypted value."
  @spec reference_changeset(secret :: t(), attrs :: map()) :: Ecto.Changeset.t(t())
  def reference_changeset(secret, attrs) do
    secret
    |> cast(attrs, [
      :name,
      :purpose,
      :updated_by_id
    ])
    |> validate_required([:name, :purpose])
    |> validate_format(:name, ~r/^[a-z][a-z0-9_.-]{1,63}$/)
    |> validate_inclusion(:purpose, ~w(provider export webhook))
  end
end
