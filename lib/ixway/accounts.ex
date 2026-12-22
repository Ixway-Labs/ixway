defmodule Ixway.Accounts do
  @moduledoc """
  The Accounts context.
  """

  import Ecto.Query, warn: false
  require Logger
  alias Ixway.{Access, Repo}

  alias Ixway.Accounts.{
    Admission,
    Assurance,
    AuthAttempts,
    IdentityPolicy,
    MFA,
    OIDC,
    Passkeys,
    User,
    UserNotifier,
    UserToken
  }

  alias Ixway.MCP.Tokens, as: MCPTokens
  alias Ixway.Operator.Settings

  # Sign-in links can be requested anonymously for any known address, so a new
  # login link retires only predecessors older than the newest
  # `@retained_login_predecessors`: a stranger's requests cannot revoke the
  # owner's still-valid link. Email-change proofs are requested only by the
  # authenticated owner and stay single-outstanding.
  @retained_login_predecessors 9
  @max_outstanding_login_tokens 20
  @max_outstanding_change_tokens 5
  @browser_session_idle_key "security.browser_session_idle_minutes"

  ## Sidebar preference

  @doc "Defers the optional Intelligence invitation for the signed-in account."
  @spec dismiss_intelligence_invitation(user :: User.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def dismiss_intelligence_invitation(%User{} = user),
    do: user |> Ecto.Changeset.change(intelligence_invitation_dismissed: true) |> Repo.update()

  @doc "Stores the home section chosen by this account."
  @spec set_home_space(user :: User.t(), space :: String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def set_home_space(%User{} = user, space) when space in ~w(me org gateway),
    do: user |> Ecto.Changeset.change(home_space: space) |> Repo.update()

  @doc "Stores the account's sidebar preference: `space` or `all`."
  @spec set_sidebar_mode(user :: User.t(), mode :: String.t()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def set_sidebar_mode(%User{} = user, mode),
    do: user |> User.sidebar_mode_changeset(mode) |> Repo.update()

  @doc """
  Whether the deployment is one person's: at most one active account and at
  most one project. Two `LIMIT 2` probes, so it is cheap, but it is still a
  query: the shell calls it only for an account that has not chosen a
  sidebar mode, and remembers the answer for a minute.
  """
  @spec single_operator?() :: boolean()
  def single_operator? do
    accounts = Repo.all(from u in User, where: u.status == "active", select: 1, limit: 2)
    projects = Repo.all(from p in Ixway.Execution.Project, select: 1, limit: 2)
    length(accounts) <= 1 and length(projects) <= 1
  end

  ## Database getters

  @doc """
  Gets a user by email.

  ## Examples

      iex> get_user_by_email("foo@example.com")
      %User{}

      iex> get_user_by_email("unknown@example.com")
      nil

  """
  @spec get_user_by_email(email :: String.t()) :: User.t() | nil
  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: email)
  end

  @doc """
  Gets a user by email and password.

  ## Examples

      iex> get_user_by_email_and_password("foo@example.com", "correct_password")
      %User{}

      iex> get_user_by_email_and_password("foo@example.com", "invalid_password")
      nil

  """
  @spec get_user_by_email_and_password(email :: term(), password :: term(), opts :: keyword()) ::
          User.t() | nil
  def get_user_by_email_and_password(email, password, opts \\ [])

  def get_user_by_email_and_password(email, password, opts)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: email)

    if AuthAttempts.allow_password?(email, user && user.id, Keyword.get(opts, :device)) do
      valid = User.valid_password?(user, password)

      if valid and match?(%User{status: "active", confirmed_at: %DateTime{}}, user) and
           IdentityPolicy.local_primary_allowed?(user, "password"),
         do: user
    end
  end

  def get_user_by_email_and_password(_, _, _), do: nil

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  @spec get_user!(id :: Ecto.UUID.t()) :: User.t()
  def get_user!(id), do: Repo.get!(User, id)

  ## User registration

  @doc """
  Registers a user.

  ## Examples

      iex> register_user(%{field: value})
      {:ok, %User{}}

      iex> register_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  @spec register_user(attrs :: map()) :: {:ok, User.t()} | {:error, atom() | Ecto.Changeset.t()}
  def register_user(attrs) do
    Admission.register(attrs)
  end

  ## Settings

  @doc "Whether primary authentication is recent enough for a sensitive account action."
  @spec sudo_mode?(user :: User.t() | nil) :: boolean()
  def sudo_mode?(%User{authenticated_at: at}), do: Assurance.recent?(at)
  def sudo_mode?(_), do: false

  @doc "Checks the persisted session and sign-in method for account changes."
  @spec recent_authentication?(user :: struct() | nil) :: boolean()
  def recent_authentication?(%User{} = user) do
    case Access.scope(user) do
      %{user: current} -> recent_primary?(current)
      _ -> false
    end
  end

  def recent_authentication?(_), do: false

  defp recent_primary?(%User{auth_session_id: id, authenticated_method: method} = user),
    do: is_binary(id) and method in ["password", "magic_link"] and sudo_mode?(user)

  @doc """
  Whether `password` is the account's current password, re-entered before a
  password, email or authenticator change. A recent sign-in alone
  is not enough: a session left open is not its holder. An account with no
  password (email-link sign-in only) has none to re-enter, and its recent
  sign-in is the check. Attempts spend the per-account password budget, so
  a stolen session cannot guess at it.
  """
  @spec current_password?(user :: User.t(), password :: term()) :: boolean()
  def current_password?(%User{hashed_password: nil}, _password), do: true

  def current_password?(%User{} = user, password) do
    AuthAttempts.allow?(:password, {:reentry, user.id}) and User.valid_password?(user, password)
  end

  defp current_password(attrs),
    do: Map.get(attrs, "current_password") || Map.get(attrs, :current_password)

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user email.

  See `Ixway.Accounts.User.email_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_email(user)
      %Ecto.Changeset{data: %User{}}

  """
  @spec change_user_email(user :: User.t(), attrs :: map(), opts :: keyword()) ::
          Ecto.Changeset.t(User.t())
  def change_user_email(user, attrs \\ %{}, opts \\ []) do
    User.email_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user email using the given token.

  If the token matches, the user email is updated and the token is deleted.
  """
  @spec update_user_email(user :: User.t(), token :: String.t()) ::
          {:ok, User.t()} | {:error, :transaction_aborted | :forbidden}
  def update_user_email(user, token) do
    if Ixway.Commands.writable?() do
      with {:ok, updated} <- update_user_email_writable(user, token) do
        notify_previous_email(user.email, updated)
        {:ok, updated}
      end
    else
      {:error, :forbidden}
    end
  end

  # After the change commits, so a failed delivery cannot undo it; the
  # previous address learns of a change it did not make.
  defp notify_previous_email(previous, %User{email: current} = user) when previous != current do
    case UserNotifier.deliver_email_changed_notice(previous, user) do
      {:ok, _email} ->
        :ok

      {:error, reason} ->
        Logger.warning("email change notice to the previous address failed: #{inspect(reason)}")
    end
  end

  defp notify_previous_email(_previous, _user), do: :ok

  defp update_user_email_writable(user, token) do
    context = "change:#{user.email}"

    Repo.transact(fn ->
      Access.lock!()

      with {:ok, query} <- UserToken.verify_change_email_token_query(token, context),
           %UserToken{sent_to: email, user_id: id} <- Repo.one(query),
           true <- id == user.id,
           %{user: current} <- Access.scope(user),
           true <- current.email == user.email and recent_primary?(current),
           {:ok, user} <- Repo.update(User.email_changeset(current, %{email: email})),
           {_count, _result} <-
             Repo.delete_all(from(UserToken, where: [user_id: ^user.id, context: ^context])) do
        {:ok, user}
      else
        _ -> {:error, :transaction_aborted}
      end
    end)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for changing the user password.

  See `Ixway.Accounts.User.password_changeset/3` for a list of supported options.

  ## Examples

      iex> change_user_password(user)
      %Ecto.Changeset{data: %User{}}

  """
  @spec change_user_password(user :: User.t(), attrs :: map(), opts :: keyword()) ::
          Ecto.Changeset.t(User.t())
  def change_user_password(user, attrs \\ %{}, opts \\ []) do
    User.password_changeset(user, attrs, opts)
  end

  @doc """
  Updates the user password.

  Returns a tuple with the updated user, as well as a list of expired tokens.

  ## Examples

      iex> update_user_password(user, %{password: ...})
      {:ok, {%User{}, [...]}}

      iex> update_user_password(user, %{password: "too short"})
      {:error, %Ecto.Changeset{}}

  """
  @spec update_user_password(user :: User.t(), attrs :: map()) ::
          {:ok, {User.t(), [UserToken.t()]}} | {:error, atom() | Ecto.Changeset.t()}
  def update_user_password(user, attrs) do
    with true <- Ixway.Commands.writable?() || {:error, :forbidden},
         {:ok, {updated, _tokens}} = result <- update_user_password_writable(user, attrs) do
      Ixway.Commands.after_commit(fn -> password_changed_notice(updated) end)
      result
    end
  end

  defp password_changed_notice(user) do
    case UserNotifier.deliver_password_changed_notice(user.email) do
      :ok ->
        :ok

      {:error, _} ->
        Access.audit(Access.deployment_operator(), :password_notice, user.id, :failed)
        Logger.warning("Password change notification delivery failed")
    end
  end

  defp update_user_password_writable(user, attrs) do
    Repo.transact(fn ->
      Access.lock!()

      case Access.scope(user) do
        %{user: current} -> update_password_if_recent(current, attrs)
        _ -> {:error, :not_found}
      end
    end)
  end

  defp update_password_if_recent(current, attrs) do
    cond do
      not recent_primary?(current) ->
        {:error, :reauthenticate}

      not current_password?(current, current_password(attrs)) ->
        {:error,
         current
         |> User.password_changeset(attrs, hash_password: false)
         |> Ecto.Changeset.add_error(:current_password, "is not valid")
         |> Map.put(:action, :update)}

      true ->
        current |> User.password_changeset(attrs) |> update_user_and_delete_all_tokens()
    end
  end

  ## Session

  @doc """
  Generates a session token.
  """
  @spec generate_user_session_token(user :: User.t(), opts :: keyword()) :: binary() | nil
  def generate_user_session_token(user, opts \\ []) do
    case issue_browser_session(user, opts) do
      {:ok, {token, _first_login?}} -> token
      {:error, :inactive_account} -> nil
    end
  end

  @doc "Issues a session and claims the one-time welcome under the same account lock."
  @spec issue_browser_session(user :: User.t(), opts :: keyword()) ::
          {:ok, {binary(), boolean()}} | {:error, :inactive_account}
  def issue_browser_session(user, opts) do
    Repo.transact(fn ->
      Access.lock!()

      with %User{status: "active"} = current <- Repo.get(User, user.id),
           {:ok, token, source} <- issue_session(user, current) do
        origin = session_origin(source)
        record_session_issue(user, current, origin)
        {:ok, {token, claim_welcome(current, origin, opts)}}
      else
        _ -> {:error, :inactive_account}
      end
    end)
  end

  defp claim_welcome(%User{welcome_pending: true} = user, :primary, opts) do
    if opts[:welcome] == true and !opts[:reissue] do
      user |> Ecto.Changeset.change(welcome_pending: false) |> Repo.update!()
      true
    else
      false
    end
  end

  defp claim_welcome(_user, _origin, _opts), do: false

  defp record_session_issue(user, current, origin) do
    action =
      if origin == :primary,
        do: :authentication_login,
        else: :authentication_session_refresh

    Access.audit!(Access.scope(current), action, current.id, current.access_version, %{
      reason: user.authenticated_method || "magic_link"
    })
  end

  defp issue_session(user, %User{identity_source: "external"} = current) do
    with :ok <- OIDC.reserve_session(current),
         {:ok, stored} <- OIDC.session_evidence(user, current),
         {:ok, limits} <- session_limits(stored, stored.authenticated_at) do
      token =
        struct!(
          %UserToken{
            token: :crypto.strong_rand_bytes(32),
            context: "session",
            user_id: current.id,
            authenticated_method: "oidc",
            authenticated_at: stored.authenticated_at,
            external_identity_id: stored.external_identity_id,
            external_identity_revision: stored.external_identity_revision,
            identity_evidence: stored.identity_evidence
          },
          limits
        )

      persist_browser_session(token, stored)
    end
  end

  defp issue_session(user, %User{identity_source: "local"} = current) do
    with true <- user.authenticated_method != "oidc",
         true <- user.authenticated_method != "passkey" or Passkeys.available?(),
         true <- session_snapshot_current?(user, current),
         {:ok, {user, source}} <- MFA.consume_session_proof(user),
         true <-
           IdentityPolicy.local_session_allowed?(
             current,
             user.authenticated_method,
             user.mfa_verified_at
           ),
         {_token, user_token} <- UserToken.build_session_token(user),
         {:ok, limits} <- local_session_limits(source, user, user_token) do
      user_token = struct!(%{user_token | mfa_verified_at: user.mfa_verified_at}, limits)
      persist_browser_session(user_token, source)
    else
      _ -> {:error, :inactive_account}
    end
  end

  defp persist_browser_session(user_token, source) do
    Repo.insert!(put_family(user_token, session_family(source)), log: false)
    {:ok, user_token.token, source}
  end

  # Preserve the original short window for internal callers that issue from a
  # user without a recorded primary-authentication time.
  defp local_session_limits(nil, %User{authenticated_at: nil}, token),
    do: fresh_session_limits(token.authenticated_at, token.expires_at)

  defp local_session_limits(source, _user, token),
    do: session_limits(source, token.authenticated_at)

  defp session_limits(%UserToken{context: "session"} = source, _authenticated_at),
    do: {:ok, UserToken.session_limits(source)}

  # Enrollment revokes the predecessor and hands its time limits to the
  # single-use proof inside the same authority transaction.
  defp session_limits(%UserToken{context: "mfa_proof", expires_at: %DateTime{}} = proof, _),
    do: {:ok, UserToken.session_limits(proof)}

  defp session_limits(%UserToken{context: "oidc_proof"} = proof, authenticated_at) do
    with {:ok, assertion_end} <- assertion_end(proof) do
      fresh_session_limits(authenticated_at, min_deadline(authenticated_at, assertion_end))
    end
  end

  defp session_limits(_primary, authenticated_at),
    do: fresh_session_limits(authenticated_at, browser_cap(authenticated_at))

  defp assertion_end(%UserToken{identity_evidence: %{"assertion_expires_at" => seconds}})
       when is_integer(seconds),
       do: DateTime.from_unix(seconds)

  defp assertion_end(%UserToken{identity_evidence: %{"assertion_expires_at" => _}}),
    do: {:error, :invalid_identity}

  # An in-flight proof written by an older release can still be exchanged
  # within the lifetime that release stored.
  defp assertion_end(%UserToken{expires_at: %DateTime{} = deadline}), do: {:ok, deadline}
  defp assertion_end(_proof), do: {:error, :invalid_identity}

  defp browser_cap(authenticated_at),
    do: DateTime.add(authenticated_at, UserToken.browser_hard_lifetime_seconds())

  defp min_deadline(authenticated_at, assertion_end),
    do: Enum.min([browser_cap(authenticated_at), assertion_end], DateTime)

  defp fresh_session_limits(authenticated_at, hard_deadline) do
    %{rows: [[utc]]} =
      Repo.query!("SELECT date_trunc('second', statement_timestamp() AT TIME ZONE 'UTC')")

    now = utc |> NaiveDateTime.truncate(:second) |> DateTime.from_naive!("Etc/UTC")

    if DateTime.compare(authenticated_at, now) != :gt and DateTime.after?(hard_deadline, now) do
      {:ok,
       %{
         active_at: now,
         expires_at: hard_deadline,
         idle_timeout_minutes: Settings.current_resolution(@browser_session_idle_key).value,
         idle_policy_revision: Settings.revision(@browser_session_idle_key)
       }}
    else
      {:error, :expired}
    end
  end

  defp session_origin(%UserToken{context: "session"}), do: :continuation

  defp session_origin(%UserToken{context: "mfa_proof", expires_at: %DateTime{}}),
    do: :continuation

  defp session_origin(_source), do: :primary

  # Validated live predecessors share a family with their descendants.
  # The authority lock serializes the first extension of a pre-family token.
  defp session_family(%UserToken{context: "session", id: id, family_id: nil}) do
    Repo.update_all(from(t in UserToken, where: t.id == ^id), [set: [family_id: id]], log: false)
    id
  end

  defp session_family(%UserToken{context: "session", family_id: family}), do: family
  defp session_family(_source), do: nil

  defp put_family(%UserToken{} = token, nil) do
    id = Ecto.UUID.generate()
    %{token | id: id, family_id: id}
  end

  defp put_family(%UserToken{} = token, family), do: %{token | family_id: family}

  @doc """
  Gets the user with the given signed token.

  If the token is valid `{user, token_inserted_at}` is returned, otherwise `nil` is returned.
  """
  @spec get_user_by_session_token(token :: term()) :: {User.t(), DateTime.t()} | nil
  def get_user_by_session_token(token) do
    case browser_session(token) do
      {:ok, user, %{inserted_at: inserted_at}} -> {user, inserted_at}
      _ -> nil
    end
  end

  @typedoc "The session time limits, issuance time, and database time when sampled."
  @type browser_session_times :: %{
          idle_deadline: DateTime.t() | nil,
          hard_deadline: DateTime.t(),
          inserted_at: DateTime.t(),
          sampled_at: DateTime.t()
        }

  @doc "Reads a browser session and its time limits without recording activity."
  @spec browser_session(token :: term()) ::
          {:ok, User.t(), browser_session_times()} | {:error, :expired | :invalid}
  def browser_session(token), do: token |> browser_session_state() |> browser_session_result()

  @doc "Finds a still-current account for the return ticket of a timed-out browser."
  @spec expired_browser_session_account_id(token :: term()) :: binary() | nil
  def expired_browser_session_account_id(token) do
    case browser_session_state(token) do
      %{expired: true, user: user} -> user.id
      _ -> nil
    end
  end

  @doc "Records due activity when it can claim the token and returns current database time limits."
  @spec record_browser_activity(token :: term()) ::
          {:ok, User.t(), browser_session_times()} | {:error, :expired | :invalid}
  def record_browser_activity(token) do
    case browser_session_state(token) do
      %{expired: false, activity_due: true} -> record_due_browser_activity(token)
      state -> browser_session_result(state)
    end
  end

  defp record_due_browser_activity(token) do
    {:ok, result} =
      Repo.transact(fn ->
        # Match revocation's lock order. Skip a busy row so a waiter never
        # keeps the shared authority lock while queued behind another token writer.
        Access.shared_lock!()

        case Repo.one(UserToken.claim_browser_session_query(token), log: false) do
          nil -> {:ok, :unclaimed}
          _id -> {:ok, record_locked_browser_activity(token)}
        end
      end)

    case result do
      :unclaimed -> browser_session(token)
      state -> browser_session_result(state)
    end
  end

  defp record_locked_browser_activity(token) do
    case browser_session_state(token) do
      %{expired: false, activity_due: true} ->
        Repo.update_all(UserToken.record_activity_query(token), [], log: false)
        browser_session_state(token)

      state ->
        state
    end
  end

  defp browser_session_state(token) when is_binary(token) do
    case Repo.one(UserToken.browser_session_query(token), log: false) do
      %{user: user} = state ->
        if Ixway.ManagedAuthority.session?(user.id, user.auth_evidence), do: state

      nil ->
        nil
    end
  end

  defp browser_session_state(_token), do: nil

  defp browser_session_result(%{expired: false, user: user} = state),
    do: {:ok, user, Map.take(state, [:idle_deadline, :hard_deadline, :inserted_at, :sampled_at])}

  defp browser_session_result(%{expired: true}), do: {:error, :expired}
  defp browser_session_result(_state), do: {:error, :invalid}

  @doc """
  Gets the user with the given magic link token.
  """
  @spec get_user_by_magic_link_token(token :: term()) :: User.t() | nil
  def get_user_by_magic_link_token(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {user, _token} <- Repo.one(query),
         true <- IdentityPolicy.local_primary_allowed?(user, "magic_link") do
      user
    else
      _ -> nil
    end
  end

  @doc """
  Previews a verified email link using current admission policy, without
  consuming it, confirming an account or granting access. Submission rechecks
  that policy under the authority lock. A pending account needs its own valid
  invitation; a legacy unconfirmed password needs trusted credential recovery.
  """
  @spec magic_link_login_preview(term()) :: {:ok, struct()} | {:error, atom()}
  def magic_link_login_preview(token) do
    with {:ok, {user, _review}} <- magic_link_review(token), do: {:ok, user}
  end

  @doc "Read-only sign-in preview, including the access a pending recipient can explicitly accept."
  @spec magic_link_review(token :: term()) :: {:ok, {User.t(), map() | nil}} | {:error, atom()}
  def magic_link_review(token) do
    with {:ok, query} <- UserToken.verify_magic_link_token_query(token),
         {_user, _token} <- Repo.one(query) do
      # Unknown secrets do not take the authority lock. A verified link is
      # reread under that lock so the preview uses the current recipient and
      # invitation state, while leaving the capability untouched.
      Repo.transact(fn ->
        Access.lock!()
        preview_magic_match(Repo.one(query))
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  defp preview_magic_match({user, _token}) do
    with :ok <- magic_link_identity(user), do: preview_magic_admission(user)
  end

  defp preview_magic_match(nil), do: {:error, :not_found}

  defp preview_magic_admission(%User{status: "pending"} = user) do
    case Admission.validate_pending(user) do
      {:ok, invitation} -> {:ok, {user, Admission.review(invitation)}}
      _ -> {:error, :admission_required}
    end
  end

  defp preview_magic_admission(user), do: {:ok, {user, nil}}

  defp magic_link_identity(%User{identity_source: "external"}), do: {:error, :not_found}

  defp magic_link_identity(%User{status: status}) when status not in ["active", "pending"],
    do: {:error, :not_found}

  defp magic_link_identity(%User{confirmed_at: nil, hashed_password: hash}) when not is_nil(hash),
    do: {:error, :credential_recovery_required}

  defp magic_link_identity(%User{} = user) do
    if IdentityPolicy.local_primary_allowed?(user, "magic_link"),
      do: :ok,
      else: {:error, :not_found}
  end

  @doc """
  Signs in an admitted local account with its mailbox proof. Confirmed accounts
  consume all outstanding sign-in links. First-time confirmation also clears
  other session tokens. An unconfirmed account with a preseeded password
  requires trusted credential recovery.

  Pending recipients review the proposed access with `magic_link_review/1`
  and pass their explicit decision to `login_user_by_magic_link/2`.
  """
  @spec login_user_by_magic_link(token :: term()) ::
          {:ok, {User.t(), [UserToken.t()]}} | {:error, atom() | Ecto.Changeset.t()}
  def login_user_by_magic_link(token), do: login_user_by_magic_link(token, :sign_in)

  @doc "Processes a mailbox proof. Browser sign-in requires an explicit decision for pending admission."
  @spec login_user_by_magic_link(token :: term(), decision :: :sign_in | :accept | :decline) ::
          {:ok, {User.t(), [UserToken.t()]} | :declined} | {:error, atom() | Ecto.Changeset.t()}
  def login_user_by_magic_link(token, decision) when decision in [:sign_in, :accept, :decline] do
    case UserToken.verify_magic_link_token_query(token) do
      {:ok, query} ->
        Repo.transact(fn ->
          Access.lock!()
          login_magic_match(Repo.one(query), decision)
        end)

      _ ->
        {:error, :not_found}
    end
  end

  defp login_magic_match({user, _}, decision) do
    with :ok <- magic_link_identity(user), do: login_admitted_magic_match(user, decision)
  end

  defp login_magic_match(nil, _decision), do: {:error, :not_found}

  defp login_admitted_magic_match(%User{status: "pending"}, :sign_in),
    do: {:error, :invitation_required}

  defp login_admitted_magic_match(%User{status: "pending"} = user, :decline),
    do: Admission.decline_pending(user)

  defp login_admitted_magic_match(_user, :decline), do: {:error, :invalid_invitation}

  defp login_admitted_magic_match(%User{status: "pending"} = user, :accept) do
    with {:ok, user} <- Admission.activate_pending(user),
         do: update_user_and_delete_all_tokens(Ecto.Changeset.change(user))
  end

  defp login_admitted_magic_match(_user, :accept), do: {:error, :invalid_invitation}

  defp login_admitted_magic_match(%User{confirmed_at: nil} = user, :sign_in) do
    if Ixway.Commands.writable?(),
      do: user |> User.confirm_changeset() |> update_user_and_delete_all_tokens(),
      else: {:error, :forbidden}
  end

  defp login_admitted_magic_match(user, :sign_in) do
    # A used link ends every other outstanding sign-in link for the account,
    # since several can now be valid at once.
    Repo.delete_all(from t in UserToken, where: t.user_id == ^user.id and t.context == "login")
    {:ok, {user, []}}
  end

  @doc ~S"""
  Delivers the update email instructions to the given user.

  ## Examples

      iex> deliver_user_update_email_instructions(user, current_email, &url(~p"/users/settings/confirm-email/#{&1}"))
      {:ok, %{to: ..., body: ...}}

  """
  @spec deliver_user_update_email_instructions(
          user :: User.t(),
          current_email :: String.t(),
          url_fun :: (String.t() -> String.t()),
          opts :: keyword()
        ) :: {:ok, Swoosh.Email.t()} | {:error, atom() | Ecto.Changeset.t()}
  def deliver_user_update_email_instructions(
        user,
        current_email,
        update_email_url_fun,
        opts \\ []
      )

  def deliver_user_update_email_instructions(%User{} = user, current_email, url_fun, opts)
      when is_binary(current_email) and is_function(url_fun, 1) do
    if Ixway.Commands.writable?() do
      deliver_update_email_writable(user, current_email, url_fun, opts)
    else
      {:error, :forbidden}
    end
  end

  def deliver_user_update_email_instructions(_, _, _, _), do: {:error, :unavailable}

  defp deliver_update_email_writable(user, current_email, url_fun, opts) do
    deliver_account_email(user, user.email, "change:#{current_email}", url_fun, opts, fn ->
      with %{user: current} <- Access.scope(user),
           true <- current.email == current_email and recent_primary?(current),
           {:password, true} <-
             {:password, current_password?(current, Keyword.get(opts, :current_password))},
           %Ecto.Changeset{valid?: true} = changeset <-
             User.email_changeset(current, %{email: user.email}) do
        {:ok, Ecto.Changeset.apply_changes(changeset)}
      else
        %Ecto.Changeset{} = changeset -> {:error, changeset}
        {:password, false} -> {:error, :current_password}
        _ -> {:error, :reauthenticate}
      end
    end)
  end

  @doc """
  Delivers the magic link login instructions to the given user.
  """
  @spec deliver_login_instructions(
          user :: User.t(),
          url_fun :: (String.t() -> String.t()),
          opts :: keyword()
        ) :: {:ok, Swoosh.Email.t()} | {:error, atom()}
  def deliver_login_instructions(user, magic_link_url_fun, opts \\ [])

  def deliver_login_instructions(%User{} = user, url_fun, opts) when is_function(url_fun, 1) do
    if Ixway.Commands.writable?(),
      do: deliver_login_writable(user, url_fun, opts),
      else: {:error, :forbidden}
  end

  def deliver_login_instructions(_, _, _), do: {:error, :unavailable}

  defp deliver_login_writable(user, url_fun, opts) do
    deliver_account_email(user, user.email, "login", url_fun, opts, fn ->
      with %User{status: status, identity_source: "local"} = current
           when status in ["active", "pending"] <- Repo.get(User, user.id),
           true <- current.email == user.email,
           true <- IdentityPolicy.local_primary_allowed?(current, "magic_link") do
        {:ok, current}
      else
        _ -> {:error, :unavailable}
      end
    end)
  end

  # Authentication delivery is external work. Its token and authority decision
  # must have committed before calling the adapter, and delivery failure must
  # leave no new capability while preserving a previously delivered link.
  defp deliver_account_email(user, recipient, context, url_fun, opts, prepare) do
    if Repo.in_transaction?() do
      {:error, :unavailable}
    else
      # A known-device claim only applies to sign-in links; email-change proofs
      # always spend the shared account and recipient budgets.
      device = if context == "login", do: Keyword.get(opts, :device)

      with true <-
             AuthAttempts.allow_mail?(user.id, recipient, Keyword.get(opts, :source), device),
           {:ok, prepared} <- prepare_email_token(context, prepare) do
        deliver_prepared_email(prepared, url_fun)
      else
        false -> {:error, :unavailable}
        error -> error
      end
    end
  end

  defp prepare_email_token(context, prepare) do
    Repo.transact(fn ->
      Access.lock!()

      with {:ok, user} <- prepare.(),
           :ok <- reserve_email_token_slot(user.id) do
        query = from t in UserToken, where: t.user_id == ^user.id and t.context == ^context

        predecessors =
          Repo.all(from t in query, order_by: [desc: t.inserted_at, desc: t.id], select: t.id)

        {encoded, token} = UserToken.build_email_token(user, context)
        token = Repo.insert!(token)
        {:ok, {user, token, encoded, predecessors}}
      end
    end)
  end

  defp reserve_email_token_slot(user_id) do
    # External delivery may overlap another resend. Never discard an unexpired
    # predecessor before knowing a replacement was delivered: all overlapping
    # adapters can fail. Existing excess is refused rather than sacrificing a
    # delivered capability, and expired tokens cannot occupy new slots.
    Repo.delete_all(UserToken.expired_email_tokens_query(user_id))

    count = fn where -> Repo.aggregate(from(t in UserToken, where: ^where), :count) end

    if count.(dynamic([t], t.user_id == ^user_id and like(t.context, "change:%"))) <
         @max_outstanding_change_tokens and
         count.(dynamic([t], t.user_id == ^user_id and t.context == "login")) <
           @max_outstanding_login_tokens,
       do: :ok,
       else: {:error, :unavailable}
  end

  defp deliver_prepared_email({user, token, encoded, predecessors}, url_fun) do
    result =
      try do
        url = url_fun.(encoded)

        if token.context == "login",
          do: UserNotifier.deliver_login_instructions(user, url),
          else: UserNotifier.deliver_update_email_instructions(user, url)
      rescue
        _ -> {:error, :delivery_failed}
      end

    case result do
      {:ok, _} ->
        # An anonymous request must not invalidate the owner's still-valid
        # earlier link: only predecessors beyond the newest few are retired.
        stale =
          if token.context == "login",
            do: Enum.drop(predecessors, @retained_login_predecessors),
            else: predecessors

        if stale != [], do: revoke_mail_tokens(from t in UserToken, where: t.id in ^stale)
        result

      _ ->
        revoke_mail_tokens(from t in UserToken, where: t.id == ^token.id)
        {:error, :delivery_failed}
    end
  end

  defp revoke_mail_tokens(query) do
    Repo.transact(fn ->
      Access.lock!()
      Repo.delete_all(query)
      {:ok, :ok}
    end)
  end

  @doc """
  Ends the browser session with the given token, together with every session
  descended from the same sign-in, so a stale tab or a copied
  predecessor cannot outlive logout. Returns `:ok`; use
  `delete_user_session_family/1` when the ended tokens are needed.
  """
  @spec delete_user_session_token(token :: term()) :: :ok
  def delete_user_session_token(token) do
    _ = delete_user_session_family(token)
    :ok
  end

  @doc "Like `delete_user_session_token/1`, returning the tokens that were ended."
  @spec delete_user_session_family(term()) :: [binary()]
  def delete_user_session_family(token) when is_binary(token) do
    {:ok, ended} =
      Repo.transact(fn ->
        Access.lock!()

        session =
          Repo.one(from(t in UserToken, where: t.token == ^token and t.context == "session"),
            log: false
          )

        {:ok, end_session_family(session)}
      end)

    ended
  end

  def delete_user_session_family(_), do: []

  defp end_session_family(nil), do: []

  defp end_session_family(%UserToken{} = session) do
    scope = Access.scope(%{id: session.user_id, auth_session_id: session.id})
    {:ok, _} = Access.audit(scope, :authentication_logout, session.user_id, :allowed)

    members =
      if session.family_id do
        from(t in UserToken,
          where:
            t.family_id == ^session.family_id and t.user_id == ^session.user_id and
              t.context == "session"
        )
      else
        from(t in UserToken, where: t.id == ^session.id)
      end

    {_, tokens} = Repo.delete_all(select(members, [t], t.token), log: false)
    Enum.uniq([session.token | tokens])
  end

  @doc false
  @spec security_snapshot_current?(supplied :: User.t(), current :: User.t()) :: boolean()
  def security_snapshot_current?(%User{} = supplied, %User{} = current) do
    supplied.id == current.id and supplied.hashed_password == current.hashed_password and
      supplied.totp_secret == current.totp_secret and
      supplied.access_version == current.access_version
  end

  defp session_snapshot_current?(%User{mfa_proof: proof}, _current) when is_binary(proof),
    do: true

  defp session_snapshot_current?(%User{auth_session_id: nil} = supplied, current),
    do: security_snapshot_current?(supplied, current)

  defp session_snapshot_current?(_supplied, _current), do: true

  ## Token helper

  defp source_session_current?(%User{mfa_proof: token} = user) when is_binary(token),
    do: MFA.proof_current?(user)

  defp source_session_current?(%User{auth_session_id: nil}), do: true

  defp source_session_current?(%User{id: user_id, auth_session_id: id}) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        Repo.exists?(
          from t in UserToken.valid_sessions_query(),
            where: t.id == ^id and t.user_id == ^user_id
        )

      _ ->
        false
    end
  end

  defp update_user_and_delete_all_tokens(changeset) do
    Repo.transact(fn ->
      Access.lock!()

      with %User{status: "active"} <- Repo.get(User, changeset.data.id),
           true <- source_session_current?(changeset.data),
           {:ok, user} <- Repo.update(changeset) do
        tokens_to_expire = Repo.all_by(UserToken, user_id: user.id)

        Repo.delete_all(from(t in UserToken, where: t.id in ^Enum.map(tokens_to_expire, & &1.id)))
        MCPTokens.revoke_for_account(user.id)

        {:ok, {user, tokens_to_expire}}
      else
        %User{} -> {:error, :not_found}
        false -> {:error, :not_found}
        nil -> {:error, :not_found}
        error -> error
      end
    end)
  end
end
