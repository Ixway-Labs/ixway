defmodule Ixway.Accounts.StandaloneEnrollment do
  @moduledoc """
  Converts an admitted local account to external sign-in after fresh proof of
  both identities and explicit confirmation. Enrollment is bound to the
  originating local session. The user keeps its ID, role and grants.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Installation, Repo}
  alias Ixway.Accounts.{ExternalIdentity, IdentityPolicy, OIDC, Passkey, User, UserToken}
  alias Ixway.Codex.Accounts, as: CodexAccounts
  alias Ixway.MCP.Tokens

  @doc "Checks whether this deployment permits existing local accounts to enroll in external sign-in."
  @spec enabled?() :: boolean()
  def enabled? do
    Commands.writable?() and OIDC.enabled?() and OIDC.config()[:standalone_enrollment] == true and
      OIDC.config()[:mfa_acrs] not in [nil, []] and
      Installation.configured()[:mode] == :standalone and
      is_nil(IdentityPolicy.recovery_owner_id())
  end

  @doc "Starts enrollment through the provider using the caller’s current local account session."
  @spec begin_login(scope :: term(), source :: term()) :: {:ok, String.t()} | {:error, atom()}
  def begin_login(scope, source) do
    Repo.transact(fn ->
      Access.lock!()

      with {:ok, current} <- local_session(scope),
           do: OIDC.begin_enrollment(source, current.auth_session_id)
    end)
  end

  @doc "Records a verified candidate for confirmation. Email claims have no role in this lookup."
  @spec stage(
          attempt :: String.t(),
          auth :: OIDC.callback_auth(),
          scope :: Ixway.Accounts.Scope.t()
        ) :: {:ok, map()} | {:error, atom()}
  def stage(attempt, auth, scope)

  def stage(
        attempt,
        %Ueberauth.Auth{
          provider: :oidc_step_up,
          strategy: Ueberauth.Strategy.Oidcc,
          extra: %Ueberauth.Auth.Extra{raw_info: %UeberauthOidcc.RawInfo{claims: claims}}
        },
        scope
      )
      when is_binary(attempt) and byte_size(attempt) == 43 do
    with {:ok, evidence} <- OIDC.evidence(claims) do
      Repo.transact(fn -> stage_locked(attempt, scope, evidence) end)
    end
  end

  def stage(_, _, _), do: {:error, :invalid_attempt}

  defp stage_locked(attempt, scope, evidence) do
    Access.lock!()

    with {:ok, current} <- local_session(scope),
         true <- OIDC.fresh_mfa?(evidence),
         true <- IdentityPolicy.authentication_allowed?(evidence, IdentityPolicy.current()) do
      result =
        Repo.query!(
          """
          UPDATE oidc_login_attempts SET finished_at=clock_timestamp(),
            verified_issuer=$3,verified_client=$4,verified_subject=$5,verified_acr=$7,
            expires_at=LEAST(expires_at,timezone('utc',to_timestamp($6::bigint)))
          WHERE token_hash=$1 AND enrollment_session_id=$2::text::uuid AND provider='oidc_step_up'
            AND consumed_at IS NOT NULL AND finished_at IS NULL AND expires_at>timezone('utc',now())
            AND policy_revision=(SELECT revision FROM oidc_identity_policy WHERE singleton)
          """,
          [
            hash(attempt),
            current.auth_session_id,
            evidence["issuer"],
            evidence["client_id"],
            evidence["subject"],
            evidence["expires_at"],
            evidence["acr"]
          ],
          log: false
        )

      if result.num_rows == 1,
        do: {:ok, Map.take(evidence, ~w(issuer subject))},
        else: {:error, :invalid_attempt}
    else
      _ -> {:error, :enrollment_refused}
    end
  end

  @doc "Removes the reviewed candidate when its originating session cancels enrollment."
  @spec discard(attempt :: String.t(), scope :: Ixway.Accounts.Scope.t() | nil) :: :ok
  def discard(attempt, %{auth_session_id: session_id})
      when is_binary(attempt) and is_binary(session_id) do
    if Commands.writable?() do
      Repo.query!(
        """
        DELETE FROM oidc_login_attempts WHERE token_hash=$1 AND enrollment_session_id=$2::text::uuid
        """,
        [hash(attempt), session_id],
        log: false
      )
    end

    :ok
  end

  def discard(_, _), do: :ok

  @doc "Confirms on the original, still assured local session and retires its local credentials."
  @spec confirm(attempt :: String.t(), scope :: Ixway.Accounts.Scope.t()) ::
          {:ok, Ecto.UUID.t()} | {:error, atom()}
  def confirm(attempt, scope) when is_binary(attempt) and byte_size(attempt) == 43 do
    result =
      Repo.transact(fn ->
        Access.lock!()

        with {:ok, current} <- local_session(scope),
             {:ok, identity} <- candidate(attempt, current.auth_session_id),
             {:ok, _binding} <- bind(current.user.id, identity) do
          user = current.user
          Access.audit!(current, :authentication_federate, user.id, user.access_version + 1)

          user
          |> Ecto.Changeset.change(
            identity_source: "external",
            hashed_password: nil,
            totp_secret: nil,
            totp_last_step: nil,
            access_version: user.access_version + 1
          )
          |> Repo.update!()

          Repo.delete_all(from p in Passkey, where: p.user_id == ^user.id)
          Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id)
          Tokens.revoke_for_account(user.id)
          {:ok, user.id}
        end
      end)

    if match?({:ok, _}, result), do: Commands.after_commit(&Access.notify_all/0)
    result
  end

  def confirm(_, _), do: {:error, :invalid_attempt}

  @doc """
  Deployment-shell revocation for an enrolled standalone account. Ordinary account
  suspension also denies browser sign-in and can be reversed by an administrator.
  Permanent revocation retains the external subject tombstone.
  """
  @spec revoke(user_id :: String.t(), expected_version :: pos_integer()) ::
          {:ok, map()} | {:error, atom()}
  def revoke(user_id, expected_version) do
    with {:ok, id} <- Ecto.UUID.cast(user_id),
         true <- is_integer(expected_version) and expected_version > 0 do
      Repo.transact(fn -> revoke_locked(id, expected_version) end)
      |> publish_revocation()
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp revoke_locked(id, expected_version) do
    operator = Access.deployment_operator()
    Access.lock!()

    with :ok <- writable(),
         %{mode: "standalone"} <- Installation.current(),
         :standalone <- Installation.configured()[:mode],
         %ExternalIdentity{status: "active"} = binding <-
           Repo.one(
             from i in ExternalIdentity,
               where: i.user_id == ^id and i.directory_id in ^directories(id)
           ),
         {:ok, user} <-
           Access.update_user(operator, id, %{status: "suspended"}, expected_version) do
      binding
      |> Ecto.Changeset.change(status: "revoked", revision: binding.revision + 1)
      |> Repo.update!()

      Access.audit!(operator, :authentication_binding_revoked, user.id, user.access_version)
      {:ok, Map.take(user, [:id, :status, :access_version])}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :binding_unavailable}
    end
  end

  @doc "Operator admission of a new least-privileged external account during company-only sign-in."
  @spec admit_member(attrs :: map()) :: {:ok, %{user_id: Ecto.UUID.t()}} | {:error, atom()}
  def admit_member(
        %{
          account_id: id,
          issuer: issuer,
          client_id: client,
          subject: subject,
          email: email,
          policy_revision: revision
        } = attrs
      )
      when map_size(attrs) == 6 and is_binary(subject) and byte_size(subject) in 1..255 and
             is_binary(email) and byte_size(email) in 3..160 and is_integer(revision) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         true <- Enum.all?([subject, email], &database_text?/1) do
      Repo.transact(fn ->
        admit_configured_member(
          id,
          email,
          %{issuer: issuer, client_id: client, subject: subject},
          revision
        )
      end)
    else
      _ -> {:error, :invalid_input}
    end
  end

  def admit_member(_), do: {:error, :invalid_input}

  defp admit_configured_member(id, email, identity, revision) do
    Access.lock!()
    config = OIDC.config()

    with :ok <- writable(),
         :standalone <- Installation.configured()[:mode],
         %{mode: "standalone"} <- Installation.current(),
         true <-
           OIDC.enabled?() and identity.issuer == config[:issuer] and
             identity.client_id == config[:client_id],
         %{"scope" => "installation", "revision" => ^revision} <-
           IdentityPolicy.standalone_policy() do
      admit_member_locked(id, email, identity)
    else
      {:error, :forbidden} = error -> error
      _ -> {:error, :current_company_policy_required}
    end
  end

  defp database_text?(value), do: String.valid?(value) and not String.contains?(value, <<0>>)

  defp writable, do: if(Commands.writable?(), do: :ok, else: {:error, :forbidden})

  defp admit_member_locked(id, email, identity) do
    case Repo.get(User, id, log: false) do
      nil ->
        with {:ok, user} <-
               %User{id: id}
               |> User.external_changeset(email, "member")
               |> Repo.insert(log: false),
             {:ok, _} <- bind(user.id, identity, "standalone-member:" <> id) do
          Access.audit!(
            Access.deployment_operator(),
            :authentication_member_admitted,
            id,
            user.access_version
          )

          {:ok, %{user_id: id}}
        else
          _ -> {:error, :identity_unavailable}
        end

      %User{identity_source: "external", status: "active", email: ^email} ->
        matches =
          Map.merge(identity, %{
            user_id: id,
            directory_id: "standalone-member:" <> id,
            status: "active"
          })

        if Repo.get_by(ExternalIdentity, Map.to_list(matches), log: false),
          do: {:ok, %{user_id: id}},
          else: {:error, :identity_unavailable}

      _ ->
        {:error, :identity_unavailable}
    end
  end

  @doc "Returns the current binding and account revisions to the deployment shell."
  @spec status(user_id :: String.t()) :: {:ok, map()} | {:error, atom()}
  def status(user_id) do
    with {:ok, id} <- Ecto.UUID.cast(user_id),
         :standalone <- Installation.configured()[:mode],
         %{mode: "standalone"} <- Installation.current(),
         status when is_map(status) <-
           Repo.one(
             from i in ExternalIdentity,
               join: u in assoc(i, :user),
               where: u.id == ^id and i.directory_id in ^directories(id),
               select: %{
                 user_id: u.id,
                 account_status: u.status,
                 access_version: u.access_version,
                 binding_status: i.status,
                 binding_revision: i.revision
               }
           ) do
      {:ok, status}
    else
      _ -> {:error, :binding_unavailable}
    end
  end

  defp publish_revocation({:ok, user} = result) do
    Commands.after_commit(fn ->
      CodexAccounts.refresh_contributions(user.id)
      Access.notify_all()
    end)

    result
  end

  defp publish_revocation(error), do: error

  defp local_session(scope) do
    with true <- enabled?(),
         %{mode: "standalone"} <- Installation.current(),
         %{
           auth_session_id: id,
           authenticated_method: "password",
           authenticated_at: %DateTime{},
           user: %User{identity_source: "local", status: "active", confirmed_at: %DateTime{}}
         } =
           current
         when is_binary(id) <- Access.current(scope),
         true <-
           DateTime.diff(DateTime.utc_now(), current.authenticated_at) in 0..600 and
             Access.assured?(current) do
      {:ok, current}
    else
      _ -> {:error, :local_verification_required}
    end
  end

  defp candidate(attempt, session_id) do
    result =
      Repo.query!(
        """
        SELECT verified_issuer, verified_client, verified_subject FROM oidc_login_attempts
        WHERE token_hash=$1 AND enrollment_session_id=$2::text::uuid AND finished_at IS NOT NULL
          AND verified_issuer=$3 AND verified_client=$4 AND verified_subject IS NOT NULL
          AND verified_acr=ANY($5::text[])
          AND expires_at>timezone('utc',now())
          AND policy_revision=(SELECT revision FROM oidc_identity_policy WHERE singleton)
        """,
        [
          hash(attempt),
          session_id,
          OIDC.config()[:issuer],
          OIDC.config()[:client_id],
          OIDC.config()[:mfa_acrs]
        ],
        log: false
      )

    case result.rows do
      [[issuer, client, subject]] -> {:ok, %{issuer: issuer, client_id: client, subject: subject}}
      _ -> {:error, :invalid_attempt}
    end
  end

  defp directories(id), do: ["standalone:" <> id, "standalone-member:" <> id]

  defp bind(user_id, identity), do: bind(user_id, identity, "standalone:" <> user_id)

  defp bind(user_id, identity, directory) do
    %ExternalIdentity{user_id: user_id, directory_id: directory}
    |> Ecto.Changeset.change(identity)
    |> Ecto.Changeset.unique_constraint(:user_id)
    |> Ecto.Changeset.unique_constraint(:directory_id)
    |> Ecto.Changeset.unique_constraint([:issuer, :subject, :client_id])
    |> Repo.insert(log: false)
    |> case do
      {:ok, binding} -> {:ok, binding}
      {:error, _} -> {:error, :identity_unavailable}
    end
  end

  defp hash(token), do: :crypto.hash(:sha256, token)
end
