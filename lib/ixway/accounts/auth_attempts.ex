defmodule Ixway.Accounts.AuthAttempts do
  @moduledoc """
  Database-backed, bounded authentication budgets shared by all serving nodes.

  Reservations commit before verification; a failed authentication transaction
  cannot roll back its budget. Subjects are hashed and raw email addresses,
  IP addresses and credentials are never stored. Successful verification does
  not reset a window, which prevents a valid password from buying unlimited
  second-factor guesses. Each expired window resets atomically.

  Only exhausted budgets are cached locally, until the database's original
  expiry. Repeated denials then avoid both a query and a contested row write.
  A cache miss, restart or another node still reserves in SQL. Cached state
  can only refuse, never grant or renew an authentication allowance.

  Anonymous password and login-link budgets stay per account (and per
  recipient), so they cap guessing and mail volume no matter how many sources
  take part. To keep an owner from being locked out by a stranger, a request
  that carries a valid known-device claim for that very account is budgeted per
  device instead (`:password_device`, `:mail_device`) and neither spends nor
  waits on the anonymous budget. The claim only selects a budget; it never
  authenticates anything. IPv6 sources are grouped by /64 in every budget key.

  The control MCP (ADR-0281) spends the same budgets per token and per person
  (`:mcp_token`, `:mcp_user`), so a harness looping on tool calls is bounded
  across every node. Proposing plans and opening credential pages also spend
  a stricter hourly budget per person (`:mcp_plan`).

  The platform API (`IXWAY_ADMIN_TOKEN` and named platform credentials) and
  the management API spend failure-only budgets per client source
  (`:admin_failure`, `:management_failure`). A valid credential spends nothing,
  so automation is never throttled for succeeding. Once a source exhausts its
  budget, `exhausted?/2` refuses it on this node before any credential is
  verified, until the window ends. Other nodes refuse after their own next
  failure, so a cluster admits at most one extra guess per node per window.
  """
  alias Ixway.{RateLimiter, Repo}

  @limits %{
    password: {10, 300},
    mfa: {10, 300},
    enrollment: {5, 600},
    mail: {5, 900},
    mail_account: {5, 900},
    # Per known device (see `IxwayWeb.DeviceCookie`); never spends the anonymous budgets.
    password_device: {10, 300},
    mail_device: {5, 900},
    invitation: {10, 900},
    # Each integration check has its own operator budget, separate from login mail.
    integration_probe: {3, 900},
    source: {60, 300},
    mcp_token: {120, 60},
    mcp_user: {300, 60},
    # Proposing a plan or opening a credential page, per person per hour
    # (ADR-0281 decision 10: writes and plans have stricter limits).
    mcp_plan: {30, 3600},
    mcp_oauth_authorize: {60, 300},
    mcp_oauth_exchange: {180, 60},
    # Failed bearer credentials per client source; successes spend nothing.
    admin_failure: {30, 300},
    management_failure: {60, 300}
  }

  @doc """
  Reserves the shared login/email-change account, recipient and source delivery
  budgets. A `device` (`{user_id, device_id}`, already verified by the caller)
  naming this very account is budgeted per device instead of the shared
  account and recipient budgets; the source budget always applies.
  """
  @spec allow_mail?(binary(), binary(), term(), term()) :: boolean()
  def allow_mail?(account_id, recipient, source \\ nil, device \\ nil)

  def allow_mail?(account_id, _recipient, source, {account_id, _} = device) do
    source_allowed(source) and allow?(:mail_device, device)
  end

  def allow_mail?(account_id, recipient, source, _device) do
    source_allowed(source) and allow?(:mail_account, account_id) and allow?(:mail, recipient)
  end

  defp source_allowed(nil), do: true
  defp source_allowed(source), do: allow?(:source, {:mail, source})

  @doc """
  Reserves a password attempt for `email`. A verified `{user_id, device_id}`
  claim matching `user_id` is budgeted per device; everything else shares the
  one per-account budget however many sources it comes from.
  """
  @spec allow_password?(binary(), binary() | nil, term()) :: boolean()
  def allow_password?(_email, user_id, {user_id, _} = device) when is_binary(user_id),
    do: allow?(:password_device, device)

  def allow_password?(email, _user_id, _device), do: allow?(:password, email)

  @doc "Hashed key of a client source, grouping IPv6 by /64; used to bound pending state."
  @spec source_key(term()) :: binary()
  def source_key(source),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({:source, normalize(source)}))

  @doc """
  Whether `subject` has exhausted the `kind` budget, from this node's cache of
  exhausted budgets only. It never queries or spends; use it before verifying
  a credential whose failures are recorded with `allow?/2`.
  """
  @spec exhausted?(kind :: atom(), subject :: term()) :: boolean()
  def exhausted?(kind, subject) when is_map_key(@limits, kind),
    do: RateLimiter.blocked?({:auth, budget_key(kind, subject)}, System.system_time(:millisecond))

  @doc "The window, in seconds, of the `kind` budget (a conservative `retry-after`)."
  @spec window_seconds(kind :: atom()) :: pos_integer()
  def window_seconds(kind) when is_map_key(@limits, kind), do: elem(Map.fetch!(@limits, kind), 1)

  @doc "Reserves an attempt from the shared budget for a subject and rejects exhausted windows."
  @spec allow?(kind :: atom(), subject :: term()) :: boolean()
  def allow?(kind, subject) when is_map_key(@limits, kind) do
    {limit, seconds} = Map.fetch!(@limits, kind)
    key = budget_key(kind, subject)
    now_ms = System.system_time(:millisecond)

    if RateLimiter.blocked?({:auth, key}, now_ms) do
      false
    else
      now = DateTime.from_unix!(div(now_ms, 1_000))
      reserve(key, limit, seconds, now)
    end
  end

  defp budget_key(kind, subject),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({kind, normalize(subject)}))

  defp reserve(key, limit, seconds, now) do
    expiry = DateTime.add(now, seconds, :second)

    %{rows: [[attempts, expires_at]]} =
      Repo.query!(
        """
        INSERT INTO account_auth_attempts (key, attempts, expires_at) VALUES ($1, 1, $2)
        ON CONFLICT (key) DO UPDATE SET
          attempts = CASE WHEN account_auth_attempts.expires_at <= $3 THEN 1
                          ELSE LEAST(account_auth_attempts.attempts + 1, $4) END,
          expires_at = CASE WHEN account_auth_attempts.expires_at <= $3 THEN $2
                            ELSE account_auth_attempts.expires_at END
        RETURNING attempts, expires_at
        """,
        [key, expiry, now, limit + 1]
      )

    if attempts <= limit do
      true
    else
      expires_at = DateTime.from_naive!(expires_at, "Etc/UTC")
      RateLimiter.block_until({:auth, key}, DateTime.to_unix(expires_at, :millisecond))
      false
    end
  end

  @doc "Removes obsolete budgets; active windows are never reset by cleanup."
  @spec prune() :: :ok
  def prune do
    # A locking IN-subquery can be rescanned by a nested-loop semi join,
    # selecting more rows after earlier deletes. Freeze one bounded batch.
    Repo.query!(
      """
      WITH batch AS MATERIALIZED (
        SELECT key FROM account_auth_attempts WHERE expires_at < $1
        ORDER BY expires_at LIMIT 1000 FOR UPDATE SKIP LOCKED
      )
      DELETE FROM account_auth_attempts AS attempts
      USING batch WHERE attempts.key = batch.key
      """,
      [DateTime.add(DateTime.utc_now(:second), -86_400, :second)]
    )

    :ok
  end

  defp normalize(subject) when is_binary(subject),
    do: subject |> String.slice(0, 1024) |> String.downcase()

  # An IPv6 host commonly controls a whole /64, so budgets keyed on a source
  # must not treat its addresses as distinct clients.
  defp normalize({a, b, c, d, _, _, _, _}) when is_integer(a), do: {:ipv6_64, a, b, c, d}

  defp normalize(subject) when is_tuple(subject),
    do: subject |> Tuple.to_list() |> Enum.map(&normalize_part/1) |> List.to_tuple()

  defp normalize(subject), do: subject

  defp normalize_part(part) when is_tuple(part), do: normalize(part)
  defp normalize_part(part), do: part
end
