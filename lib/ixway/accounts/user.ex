defmodule Ixway.Accounts.User do
  @moduledoc "Local and externally admitted user accounts, sign-in fields and personal dashboard preferences."

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @type t :: %__MODULE__{}

  schema "users" do
    field :email, :string
    field :password, :string, virtual: true, redact: true
    field :hashed_password, :string, redact: true
    field :confirmed_at, :utc_datetime
    field :authenticated_at, :utc_datetime, virtual: true
    field :authenticated_method, :string, virtual: true
    field :auth_session_id, :binary_id, virtual: true
    field :mfa_verified_at, :utc_datetime, virtual: true
    field :mfa_proof, :binary, virtual: true, redact: true
    field :identity_source, :string, default: "local"
    field :oidc_proof, :binary, virtual: true, redact: true
    field :auth_evidence, :map, virtual: true
    field :status, :string, default: "pending"
    field :role, :string, default: "member"
    field :access_version, :integer, default: 1
    field :self_content, :boolean, default: false
    field :people_read, :boolean, default: false
    field :content_read, :boolean, default: false
    field :export_aggregate, :boolean, default: false
    field :export_content, :boolean, default: false
    field :unit_scoped, :boolean, default: false
    field :totp_secret, :binary, redact: true
    field :totp_last_step, :integer
    field :invitation_id, :binary_id
    field :invitation_token, :string, virtual: true, redact: true
    field :sidebar_mode, :string
    field :intelligence_invitation_dismissed, :boolean, default: false
    field :welcome_pending, :boolean, default: true
    field :home_space, :string, default: "me"
    field :usage_analytics_opt_out, :boolean, default: false

    timestamps(type: :utc_datetime)
  end

  @doc """
  A user changeset for registering or changing the email.

  It requires the email to change otherwise an error is added.

  ## Options

    * `:validate_unique` - Set to false if you don't want to validate the
      uniqueness of the email, useful when displaying live validations.
      Defaults to `true`.
  """
  @spec email_changeset(user :: t(), attrs :: map(), opts :: keyword()) :: Ecto.Changeset.t(t())
  def email_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:email, :invitation_token])
    |> local_identity(:email)
    |> validate_email(opts)
  end

  defp validate_email(changeset, opts) do
    changeset =
      changeset
      |> validate_required([:email])
      |> validate_format(:email, ~r/^[^@,;\s]+@[^@,;\s]+$/,
        message: "must have the @ sign and no spaces"
      )
      |> validate_length(:email, max: 160)

    if Keyword.get(opts, :validate_unique, true) do
      changeset
      |> unsafe_validate_unique(:email, Ixway.Repo)
      |> unique_constraint(:email)
      |> validate_email_changed()
    else
      changeset
    end
  end

  defp validate_email_changed(changeset) do
    if get_field(changeset, :email) && get_change(changeset, :email) == nil do
      add_error(changeset, :email, "did not change")
    else
      changeset
    end
  end

  @doc "Builds an admitted external account without any local credential."
  @spec external_changeset(user :: t(), email :: String.t(), role :: String.t()) ::
          Ecto.Changeset.t(t())
  def external_changeset(user, email, role) when role in ["member", "owner"] do
    user
    |> email_changeset(%{email: email})
    |> change(
      identity_source: "external",
      status: "active",
      role: role,
      confirmed_at: DateTime.utc_now(:second)
    )
  end

  @doc """
  A user changeset for changing the password.

  It is important to validate the length of the password, as long passwords may
  be very expensive to hash for certain algorithms.

  ## Options

    * `:hash_password` - Hashes the password so it can be stored securely
      in the database and ensures the password field is cleared to prevent
      leaks in the logs. If password hashing is not needed and clearing the
      password field is not desired (like when using this changeset for
      validations on a LiveView form), this option can be set to `false`.
      Defaults to `true`.
  """
  @spec password_changeset(user :: t(), attrs :: map(), opts :: keyword()) ::
          Ecto.Changeset.t(t())
  def password_changeset(user, attrs, opts \\ []) do
    user
    |> cast(attrs, [:password])
    |> local_identity(:password)
    |> validate_confirmation(:password, message: "does not match password")
    |> validate_password(opts)
  end

  defp validate_password(changeset, opts) do
    changeset
    |> validate_required([:password])
    |> validate_length(:password, min: 12, max: 72)
    # Examples of additional password validation:
    # |> validate_format(:password, ~r/[a-z]/, message: "at least one lower case character")
    # |> validate_format(:password, ~r/[A-Z]/, message: "at least one upper case character")
    # |> validate_format(:password, ~r/[!?@#$%^&*_0-9]/, message: "at least one digit or punctuation character")
    |> maybe_hash_password(opts)
  end

  defp maybe_hash_password(changeset, opts) do
    hash_password? = Keyword.get(opts, :hash_password, true)
    password = get_change(changeset, :password)

    if hash_password? && password && changeset.valid? do
      changeset
      # If using Bcrypt, then further validate it is at most 72 bytes long
      |> validate_length(:password, max: 72, count: :bytes)
      # Hashing could be done with `Ecto.Changeset.prepare_changes/2`, but that
      # would keep the database transaction open longer and hurt performance.
      |> put_change(:hashed_password, Bcrypt.hash_pwd_salt(password))
      |> delete_change(:password)
    else
      changeset
    end
  end

  @doc """
  The sidebar preference: `"space"` (one space at a time), `"all"` (every
  permitted space) or `nil` (not chosen; the shell picks a default).
  """
  @spec sidebar_mode_changeset(user :: t(), mode :: String.t()) :: Ecto.Changeset.t(t())
  def sidebar_mode_changeset(user, mode) do
    user
    |> cast(%{sidebar_mode: mode}, [:sidebar_mode])
    |> validate_inclusion(:sidebar_mode, ~w(space all))
  end

  @doc """
  Confirms the account by setting `confirmed_at`.
  """
  @spec confirm_changeset(user :: t()) :: Ecto.Changeset.t(t())
  def confirm_changeset(user) do
    now = DateTime.utc_now(:second)
    change(user, confirmed_at: now)
  end

  @doc """
  Verifies the password.

  If there is no user or the user doesn't have a password, we call
  `Bcrypt.no_user_verify/0` to avoid timing attacks.
  """
  @spec valid_password?(user :: t() | nil, password :: String.t() | nil) :: boolean()
  def valid_password?(
        %Ixway.Accounts.User{identity_source: "local", hashed_password: hashed_password},
        password
      )
      when is_binary(hashed_password) and is_binary(password) and byte_size(password) in 1..72 do
    Bcrypt.verify_pass(password, hashed_password)
  end

  def valid_password?(_, _) do
    Bcrypt.no_user_verify()
    false
  end

  defp local_identity(%{data: %{identity_source: "external"}} = changeset, field),
    do: add_error(changeset, field, "is managed by your identity provider")

  defp local_identity(changeset, _field), do: changeset
end
