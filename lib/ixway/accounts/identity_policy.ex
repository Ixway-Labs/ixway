defmodule Ixway.Accounts.IdentityPolicy do
  @moduledoc """
  Revisioned authentication policy for this one installation.

  The configured issuer signs `identity_provider`, an immutable connection
  identifier derived from the authentication session, never a user-editable
  profile attribute. A redirect hint is only navigation; returned provenance
  and the current policy govern admission. Policy changes invalidate pending
  attempts, proofs and sessions without changing users, keys or local grants.
  """
  import Ecto.Query
  alias Ixway.{Access, Commands, Installation, Management, Repo}
  alias Ixway.Accounts.{ExternalIdentity, OIDC, User, UserToken}

  @doc "Reads the current policy from the primary database."
  @spec current() :: map()
  def current do
    [[policy]] =
      Repo.query!(
        "SELECT jsonb_build_object('revision',revision,'mode',mode,'connection',connection,'minimum_auth_time',minimum_auth_time) FROM oidc_identity_policy WHERE singleton"
      ).rows

    policy
  end

  @doc "Commits a signed, revision-checked policy and its permanent receipt."
  @spec configure(token :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def configure(token, payload) do
    result =
      Management.command(token, "directory:write", "directory.policy", payload, fn _, _ ->
        Access.lock!()
        configure_locked(payload)
      end)

    if match?({:ok, _}, result), do: Commands.after_commit(&Access.notify_all/0)
    result
  end

  @doc "Returns the local recovery exception attached to the current deployment policy."
  @spec recovery_owner_id() :: Ecto.UUID.t() | nil
  def recovery_owner_id do
    %{rows: [[id]]} =
      Repo.query!("SELECT recovery_owner_id::text FROM oidc_identity_policy WHERE singleton")

    id
  end

  @doc "Reads the standalone operator policy, including its scope and exact local recovery identity."
  @spec standalone_policy() :: map()
  def standalone_policy do
    %{rows: [[policy]]} =
      Repo.query!("""
      SELECT jsonb_build_object('revision',revision,'mode',mode,'connection',connection,
        'minimum_auth_time',minimum_auth_time,'scope',
        CASE WHEN recovery_owner_id IS NULL THEN 'external_accounts' ELSE 'installation' END,
        'recovery_owner_id',recovery_owner_id) FROM oidc_identity_policy WHERE singleton
      """)

    policy
  end

  @doc "Anonymous presentation for a standalone installation. An empty directory keeps local bootstrap."
  @spec provider_only_login?() :: boolean()
  def provider_only_login? do
    OIDC.enabled?() and Installation.configured()[:mode] == :standalone and
      OIDC.provider_ready?() and all_users_bound?()
  end

  defp all_users_bound? do
    issuer = OIDC.config()[:issuer]
    client = OIDC.config()[:client_id]

    # Service principals have their own tables. Every active interactive user
    # must have a live binding for this registration. NULL from an empty set
    # keeps first-owner bootstrap available.
    Repo.one(
      from u in User,
        left_join: i in ExternalIdentity,
        on:
          i.user_id == u.id and i.status == "active" and i.issuer == ^issuer and
            i.client_id == ^client,
        where: u.status == "active",
        select: fragment("bool_and(? = 'external' AND ? IS NOT NULL)", u.identity_source, i.id)
    ) == true
  end

  @doc "Indicates whether the designated recovery account has working local credential material."
  @spec recovery_readiness() :: :undesignated | :configured | :unavailable
  def recovery_readiness do
    case recovery_owner_id() do
      nil -> :undesignated
      id -> if recovery_identity?(Repo.get(User, id), id), do: :configured, else: :unavailable
    end
  end

  @doc false
  @spec local_primary_allowed?(user :: User.t(), method :: String.t()) :: boolean()
  def local_primary_allowed?(%User{} = user, method) do
    case recovery_owner_id() do
      nil ->
        true

      id ->
        method == "password" and recovery_identity?(user, id)
    end
  end

  @doc false
  @spec local_session_allowed?(
          user :: User.t(),
          method :: String.t() | nil,
          verified_at :: DateTime.t() | nil
        ) :: boolean()
  def local_session_allowed?(user, method, verified_at) do
    case recovery_owner_id() do
      nil ->
        true

      id ->
        recovery_identity?(user, id) and method == "password" and is_struct(verified_at, DateTime)
    end
  end

  defp recovery_identity?(user, id),
    do:
      match?(
        %User{
          id: ^id,
          role: "owner",
          status: "active",
          identity_source: "local",
          hashed_password: password,
          totp_secret: secret
        }
        when is_binary(password) and is_binary(secret),
        user
      )

  @doc "Changes the standalone broker policy from the deployment shell."
  @spec configure_standalone(
          mode :: :required | :optional,
          connection :: String.t() | nil,
          revision :: non_neg_integer()
        ) :: {:ok, map()} | {:error, atom()}
  def configure_standalone(mode, connection, revision)
      when mode in [:required, :optional] and is_integer(revision) and revision >= 0,
      do: configure_standalone(mode, connection, revision, nil)

  def configure_standalone(_, _, _), do: {:error, :invalid_input}

  @doc "Requires company sign-in installation-wide with one proven password-and-TOTP owner."
  @spec require_company(
          connection :: String.t(),
          owner_id :: Ecto.UUID.t(),
          revision :: non_neg_integer()
        ) :: {:ok, map()} | {:error, atom()}
  def require_company(connection, owner_id, revision)
      when is_integer(revision) and revision >= 0 do
    case Ecto.UUID.cast(owner_id) do
      {:ok, id} -> configure_standalone(:required, connection, revision, id)
      :error -> {:error, :invalid_input}
    end
  end

  def require_company(_, _, _), do: {:error, :invalid_input}

  defp configure_standalone(mode, connection, revision, recovery_id) do
    result =
      Repo.transact(fn ->
        Access.lock!()

        with :ok <- writable(),
             :standalone <- Installation.configured()[:mode],
             %{mode: "standalone"} <- Installation.current(),
             :ok <- standalone_ready(mode, connection, recovery_id),
             :ok <- enrollment_complete(recovery_id),
             {:ok, policy} <-
               write_policy(
                 %{
                   "operation_id" => Ecto.UUID.generate(),
                   "expected_revision" => revision,
                   "mode" => Atom.to_string(mode),
                   "connection" => connection
                 },
                 recovery_id
               ) do
          Access.audit!(
            Access.deployment_operator(),
            :authentication_policy_change,
            recovery_id,
            policy["revision"]
          )

          {:ok, Map.merge(policy, standalone_policy())}
        else
          {:error, reason} -> {:error, reason}
          _ -> {:error, :standalone_required}
        end
      end)

    if match?({:ok, _}, result), do: Commands.after_commit(&Access.notify_all/0)
    result
  end

  defp writable, do: if(Commands.writable?(), do: :ok, else: {:error, :forbidden})

  defp enrollment_complete(nil), do: :ok

  defp enrollment_complete(recovery_id) do
    pending =
      from u in User,
        where: u.id != ^recovery_id and u.identity_source == "local" and u.status == "active"

    if Repo.exists?(pending), do: {:error, :local_accounts_pending}, else: :ok
  end

  defp standalone_ready(:optional, nil, nil), do: :ok

  defp standalone_ready(:required, connection, recovery_id) when is_binary(connection) do
    if OIDC.enabled?() and valid_connection?(connection) do
      ten_minutes_ago = DateTime.add(DateTime.utc_now(:second), -600)
      trusted = OIDC.config()[:mfa_acrs] || []

      cond do
        not Repo.exists?(proven_owner(connection, trusted, ten_minutes_ago)) ->
          {:error, :verified_owner_login_required}

        not Repo.exists?(recovery_owner(ten_minutes_ago, recovery_id)) ->
          {:error, :verified_recovery_owner_required}

        true ->
          :ok
      end
    else
      {:error, :invalid_input}
    end
  end

  defp standalone_ready(_, _, _), do: {:error, :invalid_input}

  defp proven_owner(connection, trusted, ten_minutes_ago) do
    # Read through the normal eligibility predicate, including binding revision
    # and policy. No claimed email, role or navigation hint can provide proof.

    from [t, u, _] in UserToken.valid_sessions_query(),
      where: u.role == "owner" and t.authenticated_method == "oidc",
      where: t.authenticated_at >= ^ten_minutes_ago,
      where: fragment("?->>'identity_provider' = ?", t.identity_evidence, ^connection),
      where: fragment("?->>'acr' = ANY(?::text[])", t.identity_evidence, ^trusted)
  end

  defp recovery_owner(ten_minutes_ago, id) do
    query =
      from [t, u, _] in UserToken.valid_sessions_query(),
        where:
          u.role == "owner" and u.identity_source == "local" and not is_nil(u.hashed_password),
        where: t.authenticated_method == "password" and t.authenticated_at >= ^ten_minutes_ago,
        where: not is_nil(u.totp_secret) and t.mfa_verified_at >= ^ten_minutes_ago

    if is_nil(id), do: query, else: where(query, [_t, u], u.id == ^id)
  end

  defp configure_locked(payload) do
    if OIDC.enabled?(), do: write_policy(payload, nil), else: {:error, :invalid_input}
  end

  defp write_policy(
         %{
           "operation_id" => operation,
           "expected_revision" => revision,
           "mode" => mode,
           "connection" => connection
         } = payload,
         recovery_id
       )
       when map_size(payload) == 4 and is_integer(revision) and revision >= 0 and
              revision < 9_223_372_036_854_775_807 and mode in ~w(optional required) do
    if valid_policy?(mode, connection) do
      retire_local = recovery_id != nil or recovery_owner_id() != nil

      result =
        Repo.query!(
          """
          UPDATE oidc_identity_policy SET revision=revision+1,mode=$2,connection=$3,recovery_owner_id=$4::text::uuid,
            minimum_auth_time=floor(extract(epoch FROM clock_timestamp()))::bigint
          WHERE singleton AND revision=$1 RETURNING revision
          """,
          [revision, mode, connection, recovery_id]
        )

      case result.rows do
        [[next]] ->
          expire_credentials(retire_local, mode)

          Repo.query!("DELETE FROM oidc_login_attempts")

          {:ok,
           Map.merge(current(), %{
             "operation_id" => operation,
             "status" => "committed",
             "revision" => next
           })}

        _ ->
          {:error, :revision_conflict}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp write_policy(_, _), do: {:error, :invalid_input}

  # Crossing the installation-wide boundary also expires remember-me cookies,
  # email links and outstanding native sign-in and account challenges.
  defp expire_credentials(true, _mode), do: Repo.delete_all(UserToken)

  defp expire_credentials(false, mode) do
    methods = invalidated_methods(mode)
    Repo.delete_all(from t in UserToken, where: t.authenticated_method in ^methods)
  end

  defp invalidated_methods("required"), do: ~w(oidc passkey)
  defp invalidated_methods(_), do: ["oidc"]

  defp valid_policy?(mode, connection),
    do: valid_connection?(connection) and (mode == "optional" or is_binary(connection))

  @doc "Checks verified callback evidence, before any local proof is issued."
  @spec authentication_allowed?(evidence :: map(), policy :: map()) :: boolean()
  def authentication_allowed?(evidence, policy) do
    matches_policy?(evidence, policy) and
      (policy["mode"] == "optional" or OIDC.fresh_authentication?(evidence))
  end

  defp matches_policy?(evidence, policy) do
    policy["mode"] == "optional" or
      (is_binary(policy["connection"]) and evidence["identity_provider"] == policy["connection"] and
         is_integer(evidence["auth_time"]) and
         evidence["auth_time"] >= policy["minimum_auth_time"])
  end

  @doc "Checks stored evidence without renewing authentication or its policy revision."
  @spec session_allowed?(evidence :: term()) :: boolean()
  def session_allowed?(evidence) when is_map(evidence) do
    policy = current()

    evidence["identity_policy_revision"] == policy["revision"] and
      matches_policy?(evidence, policy)
  end

  def session_allowed?(_), do: false

  @doc false
  @spec session_filter() :: Ecto.Query.dynamic_expr()
  def session_filter do
    dynamic(
      [token, _user, _identity],
      fragment(
        """
        EXISTS(SELECT 1 FROM oidc_identity_policy p WHERE p.singleton
          AND (?->'identity_policy_revision') = to_jsonb(p.revision)
          AND (p.mode='optional' OR
            (?->>'identity_provider'=p.connection AND
             (?->'auth_time') >= to_jsonb(p.minimum_auth_time))))
        """,
        token.identity_evidence,
        token.identity_evidence,
        token.identity_evidence
      )
    )
  end

  @doc """
  Supplies deployment-selected navigation parameters, never browser overrides.
  A deployment may name its broker's connection parameter in OIDC configuration.
  Standard protocol/security parameters cannot be repurposed as connection hints.
  """
  @spec authorization_params(purpose :: :sign_in | :step_up) :: %{String.t() => String.t()}
  def authorization_params(purpose \\ :sign_in) when purpose in [:sign_in, :step_up] do
    policy = current()
    parameter = OIDC.config()[:connection_parameter]

    hint =
      if is_binary(policy["connection"]) and hint_parameter?(parameter),
        do: %{parameter => policy["connection"]},
        else: %{}

    hint
    |> Map.merge(reauthentication_params(policy["mode"], purpose))
    |> request_trusted_acr(purpose)
  end

  # A small max_age allowance accommodates brokers that compare whole-second
  # auth_time against the response clock. The interactive prompt forces login.
  defp reauthentication_params(mode, purpose) when mode == "required" or purpose == :step_up,
    do: %{"max_age" => Integer.to_string(OIDC.step_up_max_age()), "prompt" => "login"}

  defp reauthentication_params(_mode, :sign_in),
    do: %{"max_age" => Integer.to_string(OIDC.sign_in_max_age())}

  defp request_trusted_acr(params, :sign_in), do: params

  defp request_trusted_acr(params, :step_up) do
    case OIDC.config()[:mfa_acrs] do
      [_ | _] = acrs -> Map.put(params, "acr_values", Enum.join(acrs, " "))
      _ -> params
    end
  end

  defp hint_parameter?(parameter) when is_binary(parameter) do
    Regex.match?(~r/\A[a-zA-Z][a-zA-Z0-9_]{0,63}\z/, parameter) and
      parameter not in ~w(client_id client_secret redirect_uri response_type response_mode scope state nonce code code_challenge code_challenge_method max_age prompt acr_values claims request request_uri purpose dpop_jkt)
  end

  defp hint_parameter?(_), do: false

  @doc false
  @spec valid_connection?(value :: term()) :: boolean()
  def valid_connection?(nil), do: true

  def valid_connection?(value) when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z0-9_.:-]{1,160}\z/, value)

  def valid_connection?(_), do: false
end
