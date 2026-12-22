defmodule Ixway.AccountsFixtures do
  @moduledoc """
  This module defines test helpers for creating
  entities via the `Ixway.Accounts` context.
  """

  import Ecto.Query

  alias Ixway.Accounts
  alias Ixway.Accounts.Scope

  def unique_user_email, do: "user#{System.unique_integer()}@example.com"
  def valid_user_password, do: "hello world!"

  def valid_user_attributes(attrs \\ %{}) do
    Enum.into(attrs, %{
      email: unique_user_email()
    })
  end

  @doc "Public registration attributes with an invitation issued by a trusted fixture owner."
  def invited_user_attributes(attrs \\ %{}) do
    attrs = valid_user_attributes(attrs)
    owner = unconfirmed_user_fixture(%{role: "owner"}) |> authenticated_fixture()

    {:ok, {_, token}} =
      Ixway.Access.invite(Scope.for_user(owner), %{email: Map.fetch!(attrs, :email)})

    Map.put(attrs, :invitation_token, token)
  end

  def unconfirmed_user_fixture(attrs \\ %{}) do
    attrs = valid_user_attributes(attrs)
    {:ok, user} = %Accounts.User{} |> Accounts.User.email_changeset(attrs) |> Ixway.Repo.insert()
    # Trusted setup explicitly assigns fixture authority; public enrollment can
    # neither set these fields nor activate an account.
    Ixway.Repo.update!(
      Ecto.Changeset.change(user, %{
        status: Map.get(attrs, :status, "active"),
        role: Map.get(attrs, :role, "operator"),
        people_read: Map.get(attrs, :people_read, true),
        content_read: Map.get(attrs, :content_read, true),
        export_aggregate: Map.get(attrs, :export_aggregate, true),
        export_content: Map.get(attrs, :export_content, true),
        self_content: Map.get(attrs, :self_content, false)
      })
    )
  end

  def user_fixture(attrs \\ %{}) do
    user = unconfirmed_user_fixture(attrs)

    token =
      extract_user_token(fn url ->
        Accounts.deliver_login_instructions(user, url)
      end)

    {:ok, {user, _expired_tokens}} =
      Accounts.login_user_by_magic_link(token)

    authenticated_fixture(user)
  end

  def passkey_fixture(user, name) do
    Ixway.Repo.insert!(%Accounts.Passkey{
      user_id: user.id,
      credential_id: :crypto.strong_rand_bytes(32),
      public_key: %{1 => 2, 3 => -7},
      name: name,
      sign_count: 0
    })
  end

  def set_password(user) do
    user = if user.auth_session_id, do: user, else: authenticated_fixture(user)

    {:ok, {user, _expired_tokens}} =
      Accounts.update_user_password(user, %{password: valid_user_password()})

    authenticated_fixture(user)
  end

  @doc "Trusted fixture session with a persisted, single-use MFA assurance proof."
  def authenticated_fixture(user) do
    proof = :crypto.strong_rand_bytes(32)
    now = proof_time()

    Ixway.Repo.insert!(%Accounts.UserToken{
      user_id: user.id,
      context: "mfa_proof",
      token: :crypto.hash(:sha256, proof),
      authenticated_at: now,
      authenticated_method: "password",
      mfa_verified_at: now
    })

    token =
      Accounts.generate_user_session_token(%{
        user
        | mfa_proof: proof,
          # Trusted setup records a password authentication event; production
          # login and persisted assurance requirements remain unchanged.
          authenticated_method: "password",
          authenticated_at: now,
          auth_session_id: nil
      })

    {user, _} = Accounts.get_user_by_session_token(token)
    user
  end

  # The BEAM checks proof freshness and PostgreSQL checks session issuance.
  # A container clock can cross a second boundary before or after the host.
  defp proof_time do
    %{rows: [[seconds]]} =
      Ixway.Repo.query!("SELECT floor(extract(epoch FROM statement_timestamp()))::bigint")

    DateTime.from_unix!(min(seconds, System.system_time(:second)))
  end

  def extract_user_token(fun) do
    {:ok, captured_email} = fun.(&"[TOKEN]#{&1}[TOKEN]")
    [_, token | _] = String.split(captured_email.text_body, "[TOKEN]")
    token
  end

  def override_session_method(token, method) do
    Ixway.Repo.update_all(from(t in Accounts.UserToken, where: t.token == ^token),
      set: [authenticated_method: method, mfa_verified_at: nil]
    )
  end

  def override_token_authenticated_at(token, authenticated_at) when is_binary(token) do
    Ixway.Repo.update_all(
      from(t in Accounts.UserToken,
        where: t.token == ^token
      ),
      set: [authenticated_at: authenticated_at]
    )
  end

  def generate_user_magic_link_token(user) do
    {encoded_token, user_token} = Accounts.UserToken.build_email_token(user, "login")
    Ixway.Repo.insert!(user_token)
    {encoded_token, user_token.token}
  end

  def offset_user_token(token, amount_to_add, unit) do
    dt = DateTime.add(DateTime.utc_now(:second), amount_to_add, unit)

    Ixway.Repo.update_all(
      from(ut in Accounts.UserToken, where: ut.token == ^token),
      set: [inserted_at: dt, authenticated_at: dt]
    )
  end
end
