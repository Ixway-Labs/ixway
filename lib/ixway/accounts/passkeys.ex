defmodule Ixway.Accounts.Passkeys do
  @moduledoc "Local account credentials and one-minute, browser-bound sign-in exchanges."
  import Ecto.Query
  alias Ixway.{Access, Accounts, Commands, ManagedPolicy, Repo}
  alias Ixway.Accounts.{IdentityPolicy, Passkey, User, UserToken}

  @doc "Checks whether a writable standalone deployment permits local passkey sign-in."
  @spec available?() :: boolean()
  def available?,
    do:
      Commands.writable?() and not ManagedPolicy.managed?() and
        IdentityPolicy.current()["mode"] == "optional"

  @doc "Returns device names and timestamps for the current local account."
  @spec list(scope :: Ixway.Accounts.Scope.t() | nil) :: [map()]
  def list(scope) do
    case Access.current(scope) do
      %{user: %User{identity_source: "local", id: id}} ->
        Repo.all(
          from k in Passkey,
            where: k.user_id == ^id,
            order_by: [asc: k.inserted_at, asc: k.id],
            select: map(k, [:id, :name, :inserted_at, :last_used_at])
        )

      _ ->
        []
    end
  end

  @doc "Verify the existing login method before adding or removing a device."
  @spec authorize_change(scope :: Ixway.Accounts.Scope.t(), password :: String.t() | nil) ::
          {:ok, Ecto.UUID.t()} | {:error, :reauthenticate}
  def authorize_change(scope, password) do
    with {:ok, current} <- management_scope(scope),
         true <- Accounts.current_password?(current.user, password) do
      {:ok, current.auth_session_id}
    else
      _ -> {:error, :reauthenticate}
    end
  end

  @doc "Binds a verified authenticator to the same account session that authorized the change."
  @spec register(
          scope :: Ixway.Accounts.Scope.t(),
          authorized_session :: Ecto.UUID.t(),
          name :: String.t(),
          data :: Wax.AuthenticatorData.t()
        ) :: {:ok, Ecto.UUID.t()} | {:error, :registration_declined}
  def register(scope, authorized_session, name, %Wax.AuthenticatorData{
        flag_user_present: true,
        flag_user_verified: true,
        sign_count: count,
        attested_credential_data: %Wax.AttestedCredentialData{
          credential_id: id,
          credential_public_key: key
        }
      })
      when is_binary(name) and byte_size(name) in 1..64 and is_binary(id) and
             byte_size(id) in 1..1023 do
    Repo.transact(fn ->
      Access.lock!()

      with {:ok, %{auth_session_id: ^authorized_session} = current} <- management_scope(scope),
           true <-
             Repo.aggregate(from(k in Passkey, where: k.user_id == ^current.user.id), :count) < 12,
           {:ok, record} <-
             %Passkey{
               user_id: current.user.id,
               name: name,
               credential_id: id,
               public_key: key,
               sign_count: count
             }
             |> Ecto.Changeset.change()
             |> Ecto.Changeset.unique_constraint(:credential_id)
             |> Repo.insert(log: false) do
        Access.audit!(current, :passkey_register, record.id, current.user.access_version)
        {:ok, record.id}
      else
        _ -> {:error, :registration_declined}
      end
    end)
  end

  def register(_, _, _, _), do: {:error, :registration_declined}

  @doc "Deletes an owned device and returns the revoked passkey session tokens."
  @spec remove(
          scope :: Ixway.Accounts.Scope.t(),
          id :: Ecto.UUID.t(),
          password :: String.t() | nil
        ) :: {:ok, [binary()]} | {:error, :reauthenticate} | :error
  def remove(scope, id, password) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, session} <- authorize_change(scope, password) do
      Repo.transact(fn -> remove_locked(scope, id, session) end)
    end
  end

  defp remove_locked(scope, id, session) do
    Access.lock!()

    with {:ok, %{auth_session_id: ^session} = current} <- management_scope(scope),
         {1, _} <-
           Repo.delete_all(
             from k in Passkey, where: k.id == ^id and k.user_id == ^current.user.id
           ) do
      # End passkey sessions and in-flight MFA exchanges even if the device was lost.
      {_, tokens} =
        Repo.delete_all(
          from(t in UserToken,
            where:
              t.user_id == ^current.user.id and
                t.authenticated_method == "passkey",
            select: t.token
          ),
          log: false
        )

      Access.audit!(current, :passkey_remove, id, current.user.access_version)
      {:ok, tokens}
    else
      _ -> {:error, :reauthenticate}
    end
  end

  defp management_scope(scope) do
    with true <- available?(),
         %{
           user:
             %User{identity_source: "local", status: "active", confirmed_at: %DateTime{}} = user
         } = current <- Access.current(scope),
         true <- current.authenticated_method in ["password", "magic_link"],
         true <- Accounts.recent_authentication?(user),
         true <- is_nil(user.totp_secret) or Access.assured?(current) do
      {:ok, current}
    else
      _ -> {:error, :reauthenticate}
    end
  end

  @doc "Look up only the verification keys for the opaque authenticator user handle."
  @spec verification_keys(handle :: term()) :: [
          %{id: binary(), record_id: Ecto.UUID.t(), public_key: map()}
        ]
  def verification_keys(handle) when is_binary(handle) and byte_size(handle) == 16 do
    if available?() do
      id = Ecto.UUID.load!(handle)

      Repo.all(
        from(k in eligible(),
          where: k.user_id == ^id,
          select: %{id: k.credential_id, record_id: k.id, public_key: k.public_key},
          limit: 12
        ),
        log: false
      )
    else
      []
    end
  end

  def verification_keys(_), do: []

  defp eligible do
    from k in Passkey,
      join: u in User,
      on: u.id == k.user_id,
      where: u.status == "active" and u.identity_source == "local" and not is_nil(u.confirmed_at)
  end

  @doc "Creates a short-lived browser-bound exchange after checking the verified authenticator and counter."
  @spec exchange(key :: map(), data :: Wax.AuthenticatorData.t(), browser :: String.t()) ::
          {:ok, String.t()} | {:error, :unavailable}
  def exchange(
        %{id: id, record_id: record},
        %Wax.AuthenticatorData{
          flag_user_present: true,
          flag_user_verified: true,
          sign_count: count
        },
        browser
      )
      when is_binary(browser) and byte_size(browser) == 43 do
    Repo.transact(fn ->
      Access.lock!()

      with true <- available?(),
           %Passkey{} = key <-
             Repo.one(from(k in eligible(), where: k.credential_id == ^id and k.id == ^record),
               log: false
             ),
           true <- (key.sign_count == 0 and count == 0) or count > key.sign_count do
        now = DateTime.utc_now(:second)
        secret = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        Repo.update!(Ecto.Changeset.change(key, sign_count: count, last_used_at: now), log: false)

        Repo.delete_all(
          from(t in UserToken,
            where:
              t.user_id == ^key.user_id and t.context == "passkey_exchange" and
                t.inserted_at <= ago(1, "minute")
          ),
          log: false
        )

        Repo.insert!(
          %UserToken{
            user_id: key.user_id,
            context: "passkey_exchange",
            token: digest(browser, secret),
            sent_to: key.id,
            authenticated_method: "passkey"
          },
          log: false
        )

        {:ok, secret}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  def exchange(_, _, _), do: {:error, :unavailable}

  @doc "Consumes the browser exchange once and invokes the login callback for the still-eligible user."
  @spec consume(browser :: String.t(), secret :: String.t(), login :: (User.t() -> value)) ::
          {:ok, value} | {:error, :unavailable}
        when value: var
  def consume(browser, secret, login)
      when is_binary(browser) and byte_size(browser) == 43 and
             is_binary(secret) and byte_size(secret) == 43 do
    Repo.transact(fn ->
      Access.lock!()
      hash = digest(browser, secret)

      with true <- available?(),
           {1, [receipt]} <-
             Repo.delete_all(
               from(t in UserToken,
                 where:
                   t.context == "passkey_exchange" and
                     t.token == ^hash and t.inserted_at > ago(1, "minute"),
                 select: t
               ),
               log: false
             ),
           %User{} = user <-
             Repo.one(
               from([k, u] in eligible(),
                 where:
                   k.id == ^receipt.sent_to and
                     k.user_id == ^receipt.user_id,
                 select: u
               ),
               log: false
             ) do
        {:ok, login.(user)}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  def consume(_, _, _), do: {:error, :unavailable}

  defp digest(browser, secret), do: :crypto.hash(:sha256, [browser, secret])
end
