defmodule Ixway.Accounts.MFA do
  @moduledoc """
  TOTP enrollment and single-use assurance proofs (RFC 6238).

  Secrets are AES-GCM encrypted under a purpose-derived deployment key. Codes
  are six digits, accepted within one 30-second step, and cannot replay a used
  step. Enrollment/replacement requires recent primary authentication and the
  current password re-entered (when the account has one); replacing
  an enrolled factor additionally requires the existing factor's assurance.
  """
  import Ecto.Query
  import Bitwise
  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{Assurance, AuthAttempts, IdentityPolicy, User, UserToken}
  alias Ixway.Batches.Cipher
  alias Ixway.MCP.Tokens, as: MCPTokens
  alias Ixway.Repo
  alias Ixway.Security.Keyring

  @doc "Creates a pending authenticator secret and setup URI after checking the current account."
  @spec begin_enrollment(scope :: term(), current_password :: String.t() | nil) ::
          {:ok, %{secret: String.t(), uri: String.t()}} | {:error, atom()}
  def begin_enrollment(scope, current_password) do
    mutate(scope, :enrollment, fn -> begin_enrollment_checked(scope, current_password) end)
  end

  defp begin_enrollment_checked(scope, current_password) do
    Repo.transact(fn ->
      Access.lock!()
      fresh = Access.refresh(scope)

      with :ok <- Keyring.require_key(),
           %{user: %User{identity_source: "local"} = user} <- fresh,
           true <- recent?(fresh.authenticated_at),
           true <- is_nil(user.totp_secret) or Access.assured?(fresh),
           {:password, true} <-
             {:password, Accounts.current_password?(user, current_password)} do
        secret = :crypto.strong_rand_bytes(20)

        Repo.delete_all(
          from t in UserToken, where: t.user_id == ^user.id and t.context == "totp_enrollment"
        )

        Repo.insert!(%UserToken{
          user_id: user.id,
          context: "totp_enrollment",
          token: encrypt(secret, user.id)
        })

        encoded = Base.encode32(secret, padding: false)

        uri =
          "otpauth://totp/" <>
            "ixway:" <>
            URI.encode(user.email, &URI.char_unreserved?/1) <>
            "?" <>
            URI.encode_query(%{
              "secret" => encoded,
              "issuer" => "ixway",
              "digits" => "6",
              "period" => "30"
            })

        {:ok, %{secret: encoded, uri: uri}}
      else
        {:error, :encryption_key_unavailable} = error -> error
        {:password, false} -> {:error, :current_password}
        _ -> {:error, :forbidden}
      end
    end)
  end

  @doc "Verifies the first code and returns the account with a one-use assurance proof."
  @spec confirm_enrollment(scope :: Ixway.Accounts.Scope.t(), code :: String.t()) ::
          {:ok, User.t()} | {:error, atom()}
  def confirm_enrollment(scope, code) do
    result = mutate(scope, :mfa, fn -> confirm_enrollment_checked(scope, code) end)
    if match?({:ok, _}, result), do: Ixway.Commands.after_commit(fn -> Access.notify_all() end)
    result
  end

  defp confirm_enrollment_checked(scope, code) do
    Repo.transact(fn ->
      Access.lock!()

      with %{user: %User{identity_source: "local"} = user} = fresh <- Access.refresh(scope),
           true <- recent?(fresh.authenticated_at),
           true <- is_nil(user.totp_secret) or Access.assured?(fresh),
           %UserToken{} = source <- Repo.get(UserToken, fresh.auth_session_id),
           %UserToken{} = enrollment <-
             Repo.one(
               from t in UserToken,
                 where: t.user_id == ^user.id and t.context == "totp_enrollment",
                 where: t.inserted_at > ago(10, "minute")
             ),
           {:ok, secret} <- decrypt(enrollment.token, user.id),
           {:ok, step} <- verify_code(secret, code, nil) do
        saved =
          Repo.update!(
            Ecto.Changeset.change(user,
              totp_secret: encrypt(secret, user.id),
              totp_last_step: step,
              access_version: user.access_version + 1
            )
          )

        Repo.delete!(enrollment)

        Repo.delete_all(
          from t in UserToken,
            where: t.user_id == ^user.id and t.context in ["session", "mfa_proof"]
        )

        MCPTokens.revoke_for_account(user.id)

        {:ok, _} = Access.audit(fresh, :mfa_enroll, user.id, :allowed)
        {:ok, proof(%{saved | auth_session_id: nil}, UserToken.session_limits(source))}
      else
        _ -> {:error, :invalid_code}
      end
    end)
  end

  @doc "Creates a five-minute, browser-held challenge after verifying a local primary credential."
  @spec begin_login(user :: User.t()) :: {:ok, String.t()} | {:error, :unavailable}
  def begin_login(%User{identity_source: "local", totp_secret: secret} = user)
      when is_binary(secret) do
    token = :crypto.strong_rand_bytes(32)

    Repo.transact(fn ->
      Access.lock!()

      if IdentityPolicy.local_primary_allowed?(user, user.authenticated_method) do
        Repo.delete_all(
          from t in UserToken,
            where:
              t.user_id == ^user.id and t.context == "login_mfa" and
                t.inserted_at <= ago(5, "minute")
        )

        Repo.insert!(
          %UserToken{
            user_id: user.id,
            context: "login_mfa",
            token: challenge_hash(user, token),
            authenticated_method: user.authenticated_method,
            authenticated_at: user.authenticated_at
          },
          log: false
        )

        {:ok, Base.url_encode64(token, padding: false)}
      else
        {:error, :unavailable}
      end
    end)
  end

  @doc "Consumes the browser's pending primary credential and TOTP together on successful verification."
  @spec finish_login(id :: Ecto.UUID.t(), encoded :: String.t(), code :: String.t()) ::
          {:ok, User.t()} | {:error, :invalid_code | :expired}
  def finish_login(id, encoded, code) do
    with {:ok, token} when byte_size(token) == 32 <- Base.url_decode64(encoded, padding: false),
         true <- AuthAttempts.allow?(:mfa, id) do
      Repo.transact(fn -> finish_login_locked(id, token, code) end)
    else
      _ -> {:error, :invalid_code}
    end
  end

  defp finish_login_locked(id, token, code) do
    Access.lock!()

    with %User{status: "active", identity_source: "local", totp_secret: secret} = user
         when is_binary(secret) <- Repo.get(User, id),
         digest = challenge_hash(user, token),
         %UserToken{} = challenge <-
           Repo.one(
             from t in UserToken,
               where:
                 t.user_id == ^id and t.context == "login_mfa" and t.token == ^digest and
                   t.inserted_at > ago(5, "minute"),
               lock: "FOR UPDATE"
           ),
         primary = %{
           user
           | authenticated_at: challenge.authenticated_at,
             authenticated_method: challenge.authenticated_method
         },
         true <- IdentityPolicy.local_primary_allowed?(user, primary.authenticated_method),
         {:ok, verified} <- verify_current(user, primary, code) do
      Repo.delete!(challenge)
      {:ok, verified}
    else
      {:error, :invalid_code} = error -> error
      _ -> {:error, :expired}
    end
  end

  defp challenge_hash(user, token) do
    {token, user.id, user.access_version, user.hashed_password, user.totp_secret}
    |> :erlang.term_to_binary()
    |> hash()
  end

  @doc "Verifies the second factor after the controller establishes primary identity."
  @spec authenticate(user :: User.t(), code :: String.t()) ::
          {:ok, User.t()} | {:error, :invalid_code}
  def authenticate(%User{id: id} = authenticated_user, code) do
    if AuthAttempts.allow?(:mfa, id),
      do: authenticate_checked(authenticated_user, code),
      else: {:error, :invalid_code}
  end

  defp authenticate_checked(%User{id: id} = authenticated_user, code) do
    Repo.transact(fn ->
      Access.lock!()

      with %User{status: "active", totp_secret: ciphertext} = user <- Repo.get(User, id),
           %User{} = primary <- current_primary(authenticated_user, user),
           true <- recent?(primary.authenticated_at),
           true <- IdentityPolicy.local_primary_allowed?(user, primary.authenticated_method),
           true <- is_binary(ciphertext) do
        verify_current(user, primary, code)
      else
        _ -> {:error, :invalid_code}
      end
    end)
  end

  defp verify_current(user, primary, code) do
    with {:ok, secret} <- decrypt(user.totp_secret, user.id),
         {:ok, step} <- verify_code(secret, code, user.totp_last_step) do
      user = Repo.update!(Ecto.Changeset.change(user, totp_last_step: step))

      {:ok,
       proof(%{
         user
         | authenticated_at: primary.authenticated_at,
           authenticated_method: primary.authenticated_method,
           auth_session_id: primary.auth_session_id
       })}
    else
      _ -> {:error, :invalid_code}
    end
  end

  # Password/magic-link login establishes a new primary identity before there
  # is a session. A step-up request must retain its persisted session authority
  # through this locked check; supplied virtual authentication fields are stale.
  defp current_primary(%User{auth_session_id: nil} = user, current) do
    if Accounts.security_snapshot_current?(user, current) and
         is_struct(user.authenticated_at, DateTime) and
         user.authenticated_method in ["password", "magic_link", "passkey"],
       do: user
  end

  defp current_primary(%User{} = user, _current) do
    case Access.scope(user) do
      %{user: primary} -> primary
      _ -> nil
    end
  end

  @doc false
  @spec consume_proof(user :: User.t()) :: {:ok, User.t()} | {:error, :inactive_account}
  def consume_proof(user) do
    with {:ok, {user, _primary}} <- consume_session_proof(user), do: {:ok, user}
  end

  @doc false
  @spec consume_session_proof(user :: User.t()) ::
          {:ok, {User.t(), UserToken.t() | nil}} | {:error, :inactive_account}
  def consume_session_proof(%User{id: id, mfa_proof: token} = user) when is_binary(token) do
    query = from t in proof_query(id, token), lock: "FOR UPDATE"

    case Repo.one(query) do
      %UserToken{} = proof -> consume_found_proof(user, proof)
      nil -> {:error, :inactive_account}
    end
  end

  def consume_session_proof(%User{id: id, auth_session_id: session_id} = user)
      when is_binary(session_id) do
    case current_session(id, session_id) do
      %UserToken{} = session ->
        {:ok, {apply_assurance(user, session, session.mfa_verified_at), session}}

      nil ->
        {:error, :inactive_account}
    end
  end

  def consume_session_proof(%User{} = user), do: {:ok, {%{user | mfa_verified_at: nil}, nil}}
  def consume_session_proof(_), do: {:error, :inactive_account}

  @doc false
  @spec proof_current?(user :: User.t() | nil) :: boolean()
  def proof_current?(%User{id: id, mfa_proof: token}) when is_binary(token) do
    with %UserToken{} = proof <- Repo.one(proof_query(id, token)),
         %UserToken{} <- proof_primary(proof) do
      true
    else
      _ -> false
    end
  end

  def proof_current?(_), do: false

  defp proof_query(id, token) do
    query =
      from t in UserToken,
        where: t.user_id == ^id and t.context == "mfa_proof" and t.token == ^hash(token),
        where: t.inserted_at > ago(5, "minute")

    UserToken.with_current_session_limits(query)
  end

  defp consume_found_proof(user, proof) do
    with %UserToken{} = primary <- proof_primary(proof),
         true <- recent?(primary.authenticated_at) do
      Repo.delete!(proof)
      {:ok, {apply_assurance(user, primary, proof.mfa_verified_at), primary}}
    else
      _ -> {:error, :inactive_account}
    end
  end

  defp proof_primary(%UserToken{source_session_id: nil} = proof) do
    if is_struct(proof.authenticated_at, DateTime) and
         proof.authenticated_method in ["password", "magic_link", "passkey"],
       do: proof
  end

  defp proof_primary(proof), do: current_session(proof.user_id, proof.source_session_id)

  defp current_session(user_id, session_id) do
    case Ecto.UUID.cast(session_id) do
      {:ok, session_id} ->
        Repo.one(
          from t in UserToken.valid_sessions_query(),
            where: t.id == ^session_id and t.user_id == ^user_id
        )

      _ ->
        nil
    end
  end

  defp apply_assurance(user, primary, mfa_verified_at) do
    %{
      user
      | authenticated_at: primary.authenticated_at,
        authenticated_method: primary.authenticated_method,
        mfa_verified_at: mfa_verified_at
    }
  end

  @doc "Computes the six-digit RFC 6238 code for a secret and Unix time."
  @spec code(secret :: binary(), unix_time :: non_neg_integer()) :: String.t()
  def code(secret, unix_time \\ System.system_time(:second)) do
    digest = :crypto.mac(:hmac, :sha, secret, <<div(unix_time, 30)::unsigned-big-64>>)
    offset = :binary.last(digest) &&& 15
    <<number::unsigned-big-32>> = binary_part(digest, offset, 4)
    rem(number &&& 0x7FFFFFFF, 1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
  end

  @doc "Seals the authenticator secret with its account ID as part of the storage context."
  @spec encrypt(secret :: binary(), user_id :: Ecto.UUID.t()) :: binary()
  def encrypt(secret, user_id) do
    Cipher.seal(Base.encode64(secret), "account/" <> user_id <> "/totp")
  end

  @doc false
  @spec key_id(ciphertext :: term()) :: String.t()
  def key_id(ciphertext) when is_binary(ciphertext) and byte_size(ciphertext) == 48, do: "legacy"

  def key_id(ciphertext) when is_binary(ciphertext) do
    case Cipher.key_id(ciphertext) do
      "invalid" -> "invalid"
      id -> id
    end
  end

  def key_id(_), do: "invalid"

  @doc false
  @spec decrypt(ciphertext :: term(), id :: Ecto.UUID.t()) ::
          {:ok, binary()} | :error | {:error, :invalid_secret}
  def decrypt(ciphertext, id) when is_binary(ciphertext) do
    case Cipher.open(ciphertext, "account/" <> id <> "/totp") do
      {:ok, plaintext} when is_binary(plaintext) -> Base.decode64(plaintext)
      _ -> decrypt_legacy(ciphertext, id)
    end
  end

  def decrypt(_, _), do: {:error, :invalid_secret}

  defp decrypt_legacy(<<nonce::binary-size(12), tag::binary-size(16), ciphertext::binary>>, id) do
    opts = Application.get_env(:ixway, :encryption_keyring, [])

    if Keyword.get(opts, :allow_legacy_reads, true) do
      root = Application.fetch_env!(:ixway, IxwayWeb.Endpoint) |> Keyword.fetch!(:secret_key_base)
      roots = [root | Map.values(Keyword.get(opts, :legacy_roots, %{}))]

      result = Enum.find_value(roots, &decrypt_with_root(&1, nonce, ciphertext, id, tag))

      result || {:error, :invalid_secret}
    else
      {:error, :invalid_secret}
    end
  rescue
    _ -> {:error, :invalid_secret}
  end

  defp decrypt_legacy(_, _), do: {:error, :invalid_secret}

  defp decrypt_with_root(root, nonce, ciphertext, id, tag) do
    key = :crypto.mac(:hmac, :sha256, root, "ixway-account-totp-v1")

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, ciphertext, id, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      _ -> nil
    end
  end

  @doc false
  @spec verify_code(
          secret :: binary(),
          code :: term(),
          last_step :: integer() | nil,
          unix_time :: non_neg_integer()
        ) :: {:ok, integer()} | {:error, :invalid_code}
  def verify_code(secret, code, last_step, unix_time \\ System.system_time(:second))

  def verify_code(secret, code, last_step, unix_time) when is_binary(code) do
    step = div(unix_time, 30)

    matched =
      Enum.find([step, step - 1, step + 1], fn candidate ->
        (is_nil(last_step) or candidate > last_step) and byte_size(code) == 6 and
          Plug.Crypto.secure_compare(code(secret, candidate * 30), code)
      end)

    if matched, do: {:ok, matched}, else: {:error, :invalid_code}
  end

  def verify_code(_, _, _, _), do: {:error, :invalid_code}

  defp proof(user, session_limits \\ %{}) do
    token = :crypto.strong_rand_bytes(32)

    Repo.insert!(
      struct!(
        %UserToken{
          user_id: user.id,
          context: "mfa_proof",
          token: hash(token),
          source_session_id: user.auth_session_id,
          authenticated_at: user.authenticated_at,
          authenticated_method: user.authenticated_method,
          mfa_verified_at: DateTime.utc_now(:second)
        },
        session_limits
      )
    )

    %{user | mfa_proof: token}
  end

  defp recent?(timestamp), do: Assurance.recent?(timestamp)
  defp hash(value), do: :crypto.hash(:sha256, value)

  defp mutate(scope, kind, fun) do
    if Ixway.Commands.writable?(), do: limited(scope, kind, fun), else: {:error, :forbidden}
  end

  defp limited(scope, kind, fun) do
    case Access.refresh(scope) do
      %{user: %User{id: id}} ->
        if AuthAttempts.allow?(kind, id), do: fun.(), else: {:error, :invalid_code}

      _ ->
        {:error, :forbidden}
    end
  end
end
