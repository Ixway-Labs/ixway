defmodule Ixway.Accounts.OIDC do
  @moduledoc """
  Optional OpenID Connect sign-in for pre-bound identities. OIDCC owns protocol
  verification (discovery, signature, issuer, audience, nonce, state and PKCE).
  This module accepts only its verified result, resolves the permanent directory
  binding and issues a single-use, short-lived local proof.

  No provider tokens are stored. Session rotation reloads evidence from storage;
  neither a browser parameter nor virtual user fields can refresh authentication
  time, extend expiry or manufacture multi-factor assurance. The ID token's
  signed expiry bounds browser lifetime separately from the evidence window.
  """
  import Ecto.Query
  alias Ixway.{Access, Repo}
  alias Ixway.Accounts.{AuthAttempts, ExternalIdentity, IdentityPolicy, User, UserToken}
  alias Oidcc.ProviderConfiguration
  alias Oidcc.ProviderConfiguration.Worker

  @typedoc "Provider callback carrying verified claims. Local identity comes from the bound issuer and subject."
  @type callback_auth :: %Ueberauth.Auth{
          provider: :oidc | :oidc_step_up,
          strategy: Ueberauth.Strategy.Oidcc,
          extra: %Ueberauth.Auth.Extra{raw_info: %UeberauthOidcc.RawInfo{claims: map()}}
        }

  @providers [:oidc, :oidc_step_up]
  @sign_in_max_age 2 * 60 * 60
  @step_up_max_age 60
  @max_pending_attempts 1000
  @max_pending_per_source 20
  @doc "Returns the deployment’s OpenID Connect options."
  @spec config() :: keyword()
  def config, do: Application.get_env(:ixway, __MODULE__, [])

  @doc "Checks the explicit deployment switch for OpenID Connect."
  @spec enabled?() :: boolean()
  def enabled?, do: config()[:enabled] == true

  @doc "Recognizes the sign-in and step-up provider names."
  @spec provider?(provider :: term()) :: boolean()
  def provider?(provider), do: provider in ~w(oidc oidc_step_up)

  @doc "Maximum provider authentication age for ordinary sign-in."
  @spec sign_in_max_age() :: pos_integer()
  def sign_in_max_age, do: @sign_in_max_age

  @doc "Maximum provider authentication age returned for fresh verification."
  @spec step_up_max_age() :: pos_integer()
  def step_up_max_age, do: @step_up_max_age

  @doc "Checks that discovery matches the configured issuer and advertises S256 support."
  @spec provider_ready?() :: boolean()
  def provider_ready? do
    with true <- enabled?(),
         pid when is_pid(pid) <- Process.whereis(:ixway_oidc),
         %ProviderConfiguration{} = provider <-
           Worker.get_provider_configuration(:ixway_oidc) do
      provider.issuer == config()[:issuer] and
        is_list(provider.code_challenge_methods_supported) and
        "S256" in provider.code_challenge_methods_supported
    else
      _ -> false
    end
  rescue
    # The named worker's ETS cache can disappear between the liveness check
    # and lookup, or discovery may not have supplied a configuration yet.
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Creates a bounded, server-side browser attempt before redirecting.

  `source` is the anonymous client source (see `IxwayWeb.AuthSource`). Pending
  state is bounded per source and overall, and a full table makes room rather
  than refusing everyone: finished attempts go first, then the oldest pending
  ones, preferring sources holding the most rows, so a flood mostly evicts its
  own attempts. An attempt that was consumed but not yet finished is the state
  the callback needs and is never evicted.
  """
  @spec begin_login(provider :: String.t(), source :: term()) ::
          {:ok, String.t()} | {:error, :invalid_attempt | :unavailable}
  def begin_login(provider, source \\ nil)

  def begin_login(provider, source) when provider in ~w(oidc oidc_step_up) do
    new_attempt(provider, source, nil)
  end

  def begin_login(_, _), do: {:error, :invalid_attempt}

  @doc false
  @spec begin_enrollment(source :: term(), session_id :: Ecto.UUID.t()) ::
          {:ok, String.t()} | {:error, :unavailable}
  def begin_enrollment(source, session_id), do: new_attempt("oidc_step_up", source, session_id)

  defp new_attempt(provider, source, enrollment_session) do
    source_key = if source, do: AuthAttempts.source_key(source)

    Repo.transact(fn ->
      # Serializes only creation/pruning, never discovery or provider HTTP.
      Repo.query!("SELECT pg_advisory_xact_lock(29092026, 2)")
      Repo.query!("DELETE FROM oidc_login_attempts WHERE expires_at < timezone('utc',now())")

      with true <- enabled?(),
           :ok <- make_room(source_key) do
        token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

        Repo.query!(
          "INSERT INTO oidc_login_attempts(token_hash,provider,expires_at,policy_revision,source_key,enrollment_session_id) SELECT $1,$2,timezone('utc',now())+interval '10 minutes',revision,$3,$4::text::uuid FROM oidc_identity_policy WHERE singleton",
          [hash(token), provider, source_key, enrollment_session]
        )

        {:ok, token}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  defp make_room(source_key) do
    with :ok <- trim(source_key && {:source, source_key}, @max_pending_per_source),
         do: trim(:all, @max_pending_attempts)
  end

  # Leaves room for one more row in the scope, evicting only rows that are not
  # consumed-but-unfinished; refuses when protected rows alone fill it.
  defp trim(nil, _limit), do: :ok

  defp trim(scope, limit) do
    count = trim_count(scope)
    excess = max(count - (limit - 1), 0)

    if excess > 0 do
      trim_evict(scope, excess)
      if trim_count(scope) < limit, do: :ok, else: {:error, :unavailable}
    else
      :ok
    end
  end

  # Literal statements per scope; the eviction size is a bound parameter.
  # Never evicts consumed-but-unfinished rows.
  defp trim_count({:source, key}) do
    [[count]] =
      Repo.query!("SELECT count(*) FROM oidc_login_attempts WHERE source_key = $1", [key]).rows

    count
  end

  defp trim_count(:all) do
    [[count]] = Repo.query!("SELECT count(*) FROM oidc_login_attempts", []).rows
    count
  end

  defp trim_evict({:source, key}, excess) do
    Repo.query!(
      """
      DELETE FROM oidc_login_attempts WHERE token_hash IN (
        SELECT token_hash FROM oidc_login_attempts
        WHERE source_key = $1 AND (finished_at IS NOT NULL OR consumed_at IS NULL)
        ORDER BY (finished_at IS NULL), expires_at
        LIMIT $2
      )
      """,
      [key, excess]
    )
  end

  defp trim_evict(:all, excess) do
    Repo.query!(
      """
      DELETE FROM oidc_login_attempts WHERE token_hash IN (
        SELECT token_hash FROM (
          SELECT token_hash, finished_at, expires_at, consumed_at,
                 count(*) OVER (PARTITION BY source_key) AS holding
          FROM oidc_login_attempts
        ) AS candidates
        WHERE finished_at IS NOT NULL OR consumed_at IS NULL
        ORDER BY (finished_at IS NULL), holding DESC, expires_at
        LIMIT $1
      )
      """,
      [excess]
    )
  end

  @doc "Consumes an attempt before any token exchange, including failed callbacks."
  @spec consume_login(token :: term(), provider :: String.t()) :: :ok | {:error, :invalid_attempt}
  def consume_login(token, provider) when is_binary(token) and byte_size(token) == 43 do
    case Repo.query!(
           "UPDATE oidc_login_attempts SET consumed_at=timezone('utc',now()) WHERE token_hash=$1 AND provider=$2 AND consumed_at IS NULL AND expires_at>timezone('utc',now())",
           [hash(token), provider]
         ).num_rows do
      1 -> :ok
      _ -> {:error, :invalid_attempt}
    end
  end

  def consume_login(_, _), do: {:error, :invalid_attempt}

  @doc "Converts a verified callback to a one-use local proof; never finds a user by email."
  @spec finish_login(attempt :: String.t(), auth :: callback_auth()) ::
          {:ok, User.t()} | {:error, atom()}
  def finish_login(attempt, %Ueberauth.Auth{
        provider: provider,
        strategy: Ueberauth.Strategy.Oidcc,
        extra: %Ueberauth.Auth.Extra{raw_info: %UeberauthOidcc.RawInfo{claims: claims}}
      })
      when provider in @providers and is_binary(attempt) and byte_size(attempt) == 43 do
    with {:ok, evidence} <- evidence(claims) do
      Repo.transact(fn -> finish_locked(attempt, provider, evidence) end)
    end
  end

  def finish_login(_, _), do: {:error, :invalid_identity}

  defp finish_locked(attempt, provider, evidence) do
    Access.lock!()
    policy = IdentityPolicy.current()

    finished =
      Repo.query!(
        "UPDATE oidc_login_attempts SET finished_at=timezone('utc',now()) WHERE token_hash=$1 AND provider=$2 AND consumed_at IS NOT NULL AND finished_at IS NULL AND expires_at>timezone('utc',now()) AND policy_revision=$3 AND enrollment_session_id IS NULL",
        [hash(attempt), to_string(provider), policy["revision"]]
      )

    with 1 <- finished.num_rows,
         true <- IdentityPolicy.authentication_allowed?(evidence, policy),
         %ExternalIdentity{status: "active"} = identity <-
           Repo.get_by(ExternalIdentity,
             issuer: evidence["issuer"],
             subject: evidence["subject"],
             client_id: evidence["client_id"]
           ),
         %User{status: "active", identity_source: "external"} = user <-
           Repo.get(User, identity.user_id),
         {:ok, authority} <- Ixway.ManagedAuthority.evidence(user.id),
         :ok <- verify_purpose(provider, evidence) do
      evidence =
        evidence
        |> Map.put("managed_authority", authority)
        |> Map.put("identity_policy_revision", policy["revision"])

      create_proof(user, identity, evidence)
    else
      {:error, :verification_required} = error -> error
      _ -> {:error, :invalid_identity}
    end
  end

  @doc false
  @spec evidence(claims :: term(), now :: integer()) :: {:ok, map()} | {:error, :invalid_identity}
  def evidence(claims, now \\ System.system_time(:second))

  def evidence(claims, now) when is_map(claims) do
    with true <- enabled?(),
         true <- claims["iss"] == config()[:issuer],
         true <- valid_audience?(claims),
         true <- text?(claims["sub"], 255),
         exp when is_integer(exp) and exp > now <- claims["exp"],
         iat when is_integer(iat) and iat <= now + 30 and iat > 0 <- claims["iat"],
         auth when is_integer(auth) and auth > 0 and auth <= now and auth <= iat <-
           claims["auth_time"],
         true <- auth + @sign_in_max_age > now,
         true <- valid_acr?(claims["acr"]),
         amr = Map.get(claims, "amr", []),
         true <- valid_amr?(amr),
         true <- IdentityPolicy.valid_connection?(claims["identity_provider"]) do
      {:ok,
       %{
         "issuer" => claims["iss"],
         "subject" => claims["sub"],
         "client_id" => config()[:client_id],
         "auth_time" => auth,
         "acr" => claims["acr"],
         "amr" => amr,
         "identity_provider" => claims["identity_provider"],
         "assertion_expires_at" => exp,
         "expires_at" => min(exp, auth + @sign_in_max_age)
       }}
    else
      _ -> {:error, :invalid_identity}
    end
  end

  def evidence(_, _), do: {:error, :invalid_identity}

  defp valid_audience?(claims) do
    client = config()[:client_id]
    audience = claims["aud"]

    (audience == client or (is_list(audience) and client in audience and claims["azp"] == client)) and
      (is_nil(claims["azp"]) or claims["azp"] == client)
  end

  defp create_proof(user, identity, evidence) do
    Repo.delete_all(
      from t in UserToken,
        where:
          t.user_id == ^user.id and t.context == "oidc_proof" and
            (t.inserted_at <= ago(1, "minute") or
               t.expires_at <= fragment("timezone('utc',now())"))
    )

    if Repo.aggregate(
         from(t in UserToken, where: t.user_id == ^user.id and t.context == "oidc_proof"),
         :count
       ) >= 10 do
      {:error, :unavailable}
    else
      token = :crypto.strong_rand_bytes(32)

      Repo.insert!(%UserToken{
        token: hash(token),
        context: "oidc_proof",
        user_id: user.id,
        authenticated_at: DateTime.from_unix!(evidence["auth_time"]),
        authenticated_method: "oidc",
        external_identity_id: identity.id,
        external_identity_revision: identity.revision,
        identity_evidence: evidence,
        expires_at: DateTime.from_unix!(evidence["expires_at"])
      })

      {:ok, %{user | oidc_proof: token}}
    end
  end

  @doc "Called only under the account authority lock when issuing or rotating a session."
  @spec session_evidence(supplied :: User.t(), current :: User.t()) ::
          {:ok, map()} | {:error, :invalid_identity}
  def session_evidence(
        %User{oidc_proof: proof, id: id},
        %User{identity_source: "external"} = current
      )
      when is_binary(proof) and byte_size(proof) == 32 do
    query =
      from t in UserToken,
        where:
          t.user_id == ^id and t.context == "oidc_proof" and t.token == ^hash(proof) and
            t.inserted_at > ago(1, "minute")

    case Repo.one(query) do
      %UserToken{} = stored ->
        if current_token?(stored, current) do
          Repo.delete!(stored)
          {:ok, stored}
        else
          {:error, :invalid_identity}
        end

      _ ->
        {:error, :invalid_identity}
    end
  end

  def session_evidence(
        %User{id: id, auth_session_id: session_id},
        %User{identity_source: "external"} = current
      )
      when is_binary(session_id) do
    with {:ok, session_id} <- Ecto.UUID.cast(session_id),
         %UserToken{} = stored <-
           Repo.one(
             from t in UserToken.valid_sessions_query(),
               where: t.id == ^session_id and t.user_id == ^id
           ),
         true <- current_token?(stored, current) do
      {:ok, stored}
    else
      _ -> {:error, :invalid_identity}
    end
  end

  def session_evidence(_, _), do: {:error, :invalid_identity}

  @doc "Bounds external session storage under the account lock; expiry never evicts a live session."
  @spec reserve_session(user :: User.t()) :: :ok | {:error, :session_limit}
  def reserve_session(user) do
    live =
      from(t in UserToken,
        where:
          t.user_id == ^user.id and t.context == "session" and t.authenticated_method == "oidc"
      )
      |> UserToken.with_current_session_limits()

    live_family = from t in live, where: t.family_id == parent_as(:expired).family_id

    # An expired token can still explicitly sign out its entire live family.
    Repo.delete_all(
      from t in UserToken.expired_sessions_query(),
        as: :expired,
        where: t.user_id == ^user.id and t.authenticated_method == "oidc",
        where: not exists(subquery(live_family))
    )

    if Repo.aggregate(live, :count) < 100, do: :ok, else: {:error, :session_limit}
  end

  defp current_token?(token, user) do
    enabled?() and token.authenticated_method == "oidc" and
      IdentityPolicy.session_allowed?(token.identity_evidence) and
      Ixway.ManagedAuthority.session?(user.id, token.identity_evidence) and
      DateTime.compare(token.expires_at, DateTime.utc_now()) == :gt and
      active_binding?(token, user)
  end

  defp active_binding?(token, user) do
    Repo.exists?(
      from i in ExternalIdentity,
        where:
          i.id == ^token.external_identity_id and
            i.user_id == ^user.id and i.status == "active" and
            i.revision == ^token.external_identity_revision and
            i.issuer == ^config()[:issuer] and i.client_id == ^config()[:client_id]
    )
  end

  @doc "Issuer-specific returned assurance, evaluated only on a reloaded session."
  @spec assured?(user :: User.t() | nil, seconds :: pos_integer()) :: boolean()
  def assured?(
        %User{
          identity_source: "external",
          authenticated_method: "oidc",
          auth_session_id: id,
          auth_evidence: evidence
        },
        seconds
      )
      when is_binary(id) and is_map(evidence) do
    enabled?() and evidence["issuer"] == config()[:issuer] and
      evidence["client_id"] == config()[:client_id] and
      recent_evidence?(evidence, seconds) and
      evidence["acr"] in (config()[:mfa_acrs] || [])
  end

  def assured?(_, _), do: false

  @doc "Checks that a verified callback returned fresh authentication."
  @spec fresh_authentication?(evidence :: map()) :: boolean()
  def fresh_authentication?(evidence), do: recent_evidence?(evidence, @step_up_max_age)

  @doc "Checks that a verified callback returned fresh authentication with a trusted ACR."
  @spec fresh_mfa?(evidence :: map()) :: boolean()
  def fresh_mfa?(evidence) do
    fresh_authentication?(evidence) and
      evidence["acr"] in (config()[:mfa_acrs] || [])
  end

  defp verify_purpose(:oidc, _evidence), do: :ok

  defp verify_purpose(:oidc_step_up, evidence) do
    if fresh_mfa?(evidence), do: :ok, else: {:error, :verification_required}
  end

  defp recent_evidence?(evidence, seconds) do
    now = System.system_time(:second)
    auth = evidence["auth_time"]
    expiry = evidence["expires_at"]

    is_integer(auth) and auth <= now and auth >= now - seconds and
      is_integer(expiry) and expiry > now
  end

  defp valid_acr?(value), do: is_nil(value) or text?(value, 255)

  defp valid_amr?(values),
    do: is_list(values) and length(values) <= 16 and Enum.all?(values, &text?(&1, 128))

  defp hash(token), do: :crypto.hash(:sha256, token)
  defp text?(value, max), do: is_binary(value) and byte_size(value) in 1..max
end
