defmodule Ixway.Accounts.UserToken do
  @moduledoc "Browser session records and hashed, time-limited tokens for sign-in and email changes."

  use Ecto.Schema
  import Ecto.Query
  alias Ixway.Accounts.{IdentityPolicy, OIDC, UserToken}

  @hash_algorithm :sha256
  @rand_size 32

  # It is very important to keep the magic link token expiry short,
  # since someone with access to the email may take over the account.
  @magic_link_validity_in_minutes 15
  @change_email_validity_in_days 7
  @authentication_freshness 2 * 60 * 60
  @browser_hard_lifetime 12 * 60 * 60
  @activity_write_interval 60

  @doc "Legacy authentication lifetime and sensitive-action freshness."
  @spec authentication_freshness_seconds() :: pos_integer()
  def authentication_freshness_seconds, do: @authentication_freshness

  @doc "Maximum browser session lifetime from primary sign-in."
  @spec browser_hard_lifetime_seconds() :: pos_integer()
  def browser_hard_lifetime_seconds, do: @browser_hard_lifetime

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "users_tokens" do
    field :token, :binary, redact: true
    field :context, :string
    field :sent_to, :string
    field :authenticated_at, :utc_datetime
    field :authenticated_method, :string, default: "legacy"
    field :mfa_verified_at, :utc_datetime
    # A non-nil timeout identifies a session issued under the idle policy.
    # An activity stamp alone may belong to an older installation.
    field :active_at, :utc_datetime
    field :idle_timeout_minutes, :integer
    field :idle_policy_revision, :integer
    field :external_identity_revision, :integer
    field :identity_evidence, :map
    field :expires_at, :utc_datetime
    # Sessions descended from one sign-in by reissue share a family; logout ends it.
    field :family_id, :binary_id
    belongs_to :external_identity, Ixway.Accounts.ExternalIdentity
    belongs_to :user, Ixway.Accounts.User
    belongs_to :source_session, __MODULE__

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @doc """
  Generates a token that will be stored in a signed place,
  such as session or cookie. As they are signed, those
  tokens do not need to be hashed.

  The reason why we store session tokens in the database, even
  though Phoenix already provides a session cookie, is because
  Phoenix's default session cookies are not persisted, they are
  simply signed and potentially encrypted. This means they are
  valid indefinitely, unless you change the signing/encryption
  salt.

  Therefore, storing them allows individual user
  sessions to be expired. The token system can also be extended
  to store additional data, such as the device used for logging in.
  You could then use this information to display all valid sessions
  and devices in the UI and allow users to explicitly expire any
  session they deem invalid.
  """
  @spec build_session_token(user :: Ixway.Accounts.User.t()) :: {binary(), t()}
  def build_session_token(user) do
    token = :crypto.strong_rand_bytes(@rand_size)
    dt = user.authenticated_at || DateTime.utc_now(:second)

    {token,
     %UserToken{
       token: token,
       context: "session",
       user_id: user.id,
       authenticated_at: dt,
       expires_at: DateTime.add(dt, @authentication_freshness),
       authenticated_method: user.authenticated_method || "magic_link"
     }}
  end

  @doc false
  @spec browser_session_query(token :: binary()) :: Ecto.Query.t()
  def browser_session_query(token) do
    from [t, u] in eligible_sessions_query(),
      where: t.token == ^token,
      select: %{
        user: %{
          u
          | authenticated_at: t.authenticated_at,
            authenticated_method: t.authenticated_method,
            mfa_verified_at: t.mfa_verified_at,
            auth_evidence: t.identity_evidence,
            auth_session_id: t.id
        },
        inserted_at: t.inserted_at
      },
      select_merge:
        ^%{
          hard_deadline: hard_deadline(),
          idle_deadline: idle_deadline(),
          sampled_at: current_time(),
          expired: time_expired(),
          activity_due: activity_due()
        }
  end

  @doc "One eligibility query for browser lookup, scope refresh and session rotation."
  @spec valid_sessions_query() :: Ecto.Query.t()
  def valid_sessions_query do
    expired = time_expired()
    current = dynamic(not (^expired))
    from t in eligible_sessions_query(), where: ^current
  end

  @doc false
  @spec with_current_session_limits(query :: Ecto.Queryable.t()) :: Ecto.Query.t()
  def with_current_session_limits(query) do
    expired = time_expired()
    current = dynamic([t], is_nil(t.expires_at) or not (^expired))
    from t in query, where: ^current
  end

  @doc "Terminal time-based expiry for browser sessions, independent of current account policy."
  @spec expired_sessions_query() :: Ecto.Query.t()
  def expired_sessions_query do
    from t in __MODULE__, where: t.context == "session", where: ^time_expired()
  end

  @doc false
  @spec claim_browser_session_query(token :: binary()) :: Ecto.Query.t()
  def claim_browser_session_query(token) do
    from t in by_token_and_context_query(token, "session"),
      select: t.id,
      lock: "FOR NO KEY UPDATE SKIP LOCKED"
  end

  @doc false
  @spec record_activity_query(token :: binary()) :: Ecto.Query.t()
  def record_activity_query(token) do
    due =
      from t in valid_sessions_query(),
        where: t.token == ^token,
        where: ^activity_due(),
        select: t.id

    from t in __MODULE__,
      where: t.id in subquery(due),
      update: [
        set: [
          active_at: fragment("date_trunc('second', statement_timestamp() AT TIME ZONE 'UTC')")
        ]
      ]
  end

  defp eligible_sessions_query do
    now = current_time()
    authenticated = dynamic([t], t.authenticated_at <= ^now)
    external = external_binding()
    standalone = not Ixway.ManagedPolicy.managed?()

    eligible =
      dynamic(
        [t, u, _i],
        (u.identity_source == "local" and t.authenticated_method != "oidc" and
           (t.authenticated_method != "passkey" or
              (^standalone and
                 fragment(
                   "EXISTS (SELECT 1 FROM oidc_identity_policy WHERE singleton AND mode = 'optional')"
                 )))) or ^external
      )

    from t in __MODULE__,
      join: u in assoc(t, :user),
      left_join: i in assoc(t, :external_identity),
      where: t.context == "session",
      where: ^authenticated,
      where: u.status == "active",
      where:
        u.identity_source != "local" or
          fragment(
            """
            EXISTS(SELECT 1 FROM oidc_identity_policy p WHERE p.singleton AND
              (p.recovery_owner_id IS NULL OR
                (p.recovery_owner_id=? AND ?='owner' AND ? IS NOT NULL AND ? IS NOT NULL
                 AND ?='password' AND ? IS NOT NULL)))
            """,
            u.id,
            u.role,
            u.hashed_password,
            u.totp_secret,
            t.authenticated_method,
            t.mfa_verified_at
          ),
      where: ^eligible
  end

  # Taking the minimum of the last revision for each preset gives the same
  # result as reading every edit since issuance. A later raise can never erase
  # an earlier reduction, and this subquery examines at most five rows.
  defp idle_deadline do
    dynamic(
      [t],
      type(
        fragment(
          """
          (? + LEAST(?, (
            SELECT min(f.minutes) FROM browser_session_idle_fences f WHERE f.revision > ?
          )) * INTERVAL '1 minute')
          """,
          t.active_at,
          t.idle_timeout_minutes,
          t.idle_policy_revision
        ),
        :utc_datetime
      )
    )
  end

  defp hard_deadline do
    dynamic(
      [t],
      type(
        fragment(
          """
          CASE WHEN ? IS NULL THEN LEAST(
            ?, ? + ? * INTERVAL '1 second', ? + ? * INTERVAL '1 second'
          ) ELSE LEAST(?, ? + ? * INTERVAL '1 second') END
          """,
          t.idle_timeout_minutes,
          t.expires_at,
          t.authenticated_at,
          @authentication_freshness,
          t.inserted_at,
          @authentication_freshness,
          t.expires_at,
          t.authenticated_at,
          @browser_hard_lifetime
        ),
        :utc_datetime
      )
    )
  end

  defp current_time do
    dynamic(type(fragment("(statement_timestamp() AT TIME ZONE 'UTC')"), :utc_datetime_usec))
  end

  defp time_expired do
    now = current_time()
    hard = hard_deadline()
    idle = idle_deadline()

    dynamic([t], ^hard <= ^now or (not is_nil(t.idle_timeout_minutes) and ^idle <= ^now))
  end

  defp activity_due do
    now = current_time()

    dynamic(
      [t],
      not is_nil(t.idle_timeout_minutes) and
        t.active_at <= datetime_add(^now, -@activity_write_interval, "second")
    )
  end

  @doc false
  @spec session_limits(source :: t()) :: %{
          idle_timeout_minutes: integer() | nil,
          idle_policy_revision: integer() | nil,
          active_at: DateTime.t() | nil,
          expires_at: DateTime.t() | nil
        }
  def session_limits(%UserToken{} = source) do
    %{
      idle_timeout_minutes: source.idle_timeout_minutes,
      idle_policy_revision: source.idle_policy_revision,
      active_at: source.active_at,
      expires_at: inherited_expiry(source)
    }
  end

  defp inherited_expiry(%UserToken{context: "session", idle_timeout_minutes: nil} = legacy) do
    auth_end = DateTime.add(legacy.authenticated_at, @authentication_freshness)
    insert_end = DateTime.add(legacy.inserted_at, @authentication_freshness)

    Enum.min(Enum.reject([auth_end, insert_end, legacy.expires_at], &is_nil/1), DateTime)
  end

  defp inherited_expiry(source), do: source.expires_at

  defp external_binding do
    issuer = OIDC.config()[:issuer] || "disabled"
    client = OIDC.config()[:client_id] || "disabled"
    session = external_session()
    policy = IdentityPolicy.session_filter()

    dynamic(
      [t, u, i],
      ^session and ^policy and i.user_id == u.id and i.status == "active" and
        i.revision == t.external_identity_revision and i.issuer == ^issuer and
        i.client_id == ^client
    )
  end

  defp external_session do
    enabled = OIDC.enabled?()

    dynamic(
      [t, u, _i],
      ^enabled and u.identity_source == "external" and
        t.authenticated_method == "oidc" and not is_nil(t.expires_at)
    )
  end

  @doc """
  Builds a token and its hash to be delivered to the user's email.

  The non-hashed token is sent to the user email while the
  hashed part is stored in the database. The original token cannot be reconstructed,
  which means anyone with read-only access to the database cannot directly use
  the token in the application to gain access. Furthermore, if the user changes
  their email in the system, the tokens sent to the previous email are no longer
  valid.

  Users can easily adapt the existing code to provide other types of delivery methods,
  for example, by phone numbers.
  """
  @spec build_email_token(user :: Ixway.Accounts.User.t(), context :: String.t()) ::
          {String.t(), t()}
  def build_email_token(user, context) do
    build_hashed_token(user, context, user.email)
  end

  defp build_hashed_token(user, context, sent_to) do
    token = :crypto.strong_rand_bytes(@rand_size)
    hashed_token = :crypto.hash(@hash_algorithm, token)

    {Base.url_encode64(token, padding: false),
     %UserToken{
       token: hashed_token,
       context: context,
       sent_to: sent_to,
       user_id: user.id
     }}
  end

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  If found, the query returns a tuple of the form `{user, token}`.

  The given token is valid if it matches its hashed counterpart in the
  database. This function also checks whether the token has expired. The context
  of a magic link token is always "login".
  """
  @spec verify_magic_link_token_query(token :: term()) :: {:ok, Ecto.Query.t()} | :error
  def verify_magic_link_token_query(token) when is_binary(token) and byte_size(token) == 43 do
    case Base.url_decode64(token, padding: false) do
      {:ok, decoded_token} when byte_size(decoded_token) == @rand_size ->
        hashed_token = :crypto.hash(@hash_algorithm, decoded_token)

        query =
          from token in by_token_and_context_query(hashed_token, "login"),
            join: user in assoc(token, :user),
            where: token.inserted_at > ago(^@magic_link_validity_in_minutes, "minute"),
            where: token.sent_to == user.email,
            select: {user, token}

        {:ok, query}

      _ ->
        :error
    end
  end

  def verify_magic_link_token_query(_), do: :error

  @doc """
  Checks if the token is valid and returns its underlying lookup query.

  The query returns the user_token found by the token, if any.

  This is used to validate requests to change the user
  email.
  The given token is valid if it matches its hashed counterpart in the
  database and if it has not expired (after @change_email_validity_in_days).
  The context must always start with "change:".
  """
  @spec verify_change_email_token_query(token :: term(), context :: term()) ::
          {:ok, Ecto.Query.t()} | :error
  def verify_change_email_token_query(token, "change:" <> _ = context)
      when is_binary(token) and byte_size(token) == 43 do
    case Base.url_decode64(token, padding: false) do
      {:ok, decoded_token} when byte_size(decoded_token) == @rand_size ->
        hashed_token = :crypto.hash(@hash_algorithm, decoded_token)

        query =
          from token in by_token_and_context_query(hashed_token, context),
            where: token.inserted_at > ago(@change_email_validity_in_days, "day")

        {:ok, query}

      _ ->
        :error
    end
  end

  def verify_change_email_token_query(_, _), do: :error

  @doc false
  @spec expired_email_tokens_query(user_id :: String.t()) :: Ecto.Query.t()
  def expired_email_tokens_query(user_id) do
    from token in UserToken,
      where: token.user_id == ^user_id,
      where:
        (token.context == "login" and
           token.inserted_at <= ago(@magic_link_validity_in_minutes, "minute")) or
          (like(token.context, "change:%") and
             token.inserted_at <= ago(@change_email_validity_in_days, "day"))
  end

  defp by_token_and_context_query(token, context) do
    from UserToken, where: [token: ^token, context: ^context]
  end
end
