defmodule Ixway.Accounts.AuthenticationConcurrencyTest.BlockedMailAdapter do
  use Swoosh.Adapter

  @impl true
  def deliver(_email, config) do
    send(config[:test_parent], {:mail_delivery_started, self()})

    receive do
      :fail_delivery -> {:error, :provider_unavailable}
    after
      5000 -> {:error, :delivery_timeout}
    end
  end
end

defmodule Ixway.Accounts.AuthenticationConcurrencyTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ixway.{Access, Accounts, Repo}
  alias Ixway.Accounts.{Admission, AuthAttempts, Invitation, MFA, Scope, User, UserToken}

  @moduletag :capture_log

  setup do
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 12})
    Repo.put_dynamic_repo(pool)
    subject = "auth-race-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    email = subject <> "@example.com"

    user =
      %User{}
      |> User.email_changeset(%{email: email})
      |> Ecto.Changeset.change(status: "active", confirmed_at: DateTime.utc_now(:second))
      |> Repo.insert!()

    keys =
      Enum.map([subject, user.id], &attempt_key(:mfa, &1)) ++
        [attempt_key(:mail_account, user.id), attempt_key(:mail, user.email)]

    on_exit(fn ->
      {:ok, cleanup_pool} =
        Repo.start_link(name: nil, pool: DBConnection.ConnectionPool, pool_size: 1)

      original = Repo.put_dynamic_repo(cleanup_pool)

      try do
        Repo.delete_all(from u in User, where: u.id == ^user.id)
        Repo.query!("DELETE FROM account_auth_attempts WHERE key = ANY($1::bytea[])", [keys])
      after
        Repo.put_dynamic_repo(original)
        Supervisor.stop(cleanup_pool)
      end
    end)

    %{pool: pool, user: user, subject: subject}
  end

  test "simultaneous use of one TOTP code creates exactly one proof on separate committed connections",
       %{pool: pool, user: user} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    {primary, _token} = primary_session!(user)
    code = MFA.code(secret)
    results = race(pool, 2, fn -> MFA.authenticate(primary, code) end)

    assert Enum.count(results, &match?({:ok, %User{}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_code})) == 1
    assert Repo.get!(User, user.id).totp_last_step

    assert Repo.aggregate(
             from(t in UserToken, where: t.user_id == ^user.id and t.context == "mfa_proof"),
             :count
           ) == 1
  end

  test "simultaneous exchange of one MFA proof mints exactly one session",
       %{pool: pool, user: user} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    {primary, _token} = primary_session!(user)
    assert {:ok, proof} = MFA.authenticate(primary, MFA.code(secret))
    results = race(pool, 2, fn -> Accounts.generate_user_session_token(proof) end)

    assert Enum.count(results, &is_binary/1) == 1
    assert Enum.count(results, &is_nil/1) == 1

    assert Repo.aggregate(
             from(t in UserToken, where: t.user_id == ^user.id and t.context == "session"),
             :count
           ) == 2

    refute Repo.exists?(
             from t in UserToken, where: t.user_id == ^user.id and t.context == "mfa_proof"
           )
  end

  test "a busy token returns passive deadlines while an unrelated exclusive command proceeds",
       %{pool: pool, user: user} do
    first = due_browser_token!(user)
    second = due_browser_token!(user)
    parent = self()
    original_version = browser_token_version(first)
    assert {:ok, _, original} = Accounts.browser_session(first)

    holder =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)

        Repo.transact(fn ->
          Repo.one!(
            from(t in UserToken,
              where: t.context == "session" and t.token == ^first,
              select: t.id,
              lock: "FOR NO KEY UPDATE"
            ),
            log: false
          )

          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(parent, {:holding_token, backend})
          assert_receive :refresh_held_token, 10_000

          assert {:ok, _, %{idle_deadline: deadline}} = Accounts.record_browser_activity(first)
          {:ok, {deadline, browser_token_version(first)}}
        end)
      end)

    assert_receive {:holding_token, holder_backend}, 5_000

    waiter =
      Task.async(fn ->
        concurrent_call(pool, parent, fn -> Accounts.record_browser_activity(first) end)
      end)

    waiter_pid = waiter.pid
    assert_receive {:ready, ^waiter_pid, waiter_backend}, 5_000
    refute waiter_backend == holder_backend
    send(waiter_pid, :start)

    assert {:ok, _, skipped} = Task.await(waiter, 3_000)
    assert skipped.idle_deadline == original.idle_deadline
    assert DateTime.after?(skipped.sampled_at, original.sampled_at)
    assert browser_token_version(first) == original_version

    other_run =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)
        Accounts.delete_user_session_family(second)
      end)

    assert [^second] = Task.await(other_run, 3_000)
    send(holder.pid, :refresh_held_token)

    assert {:ok, {deadline, updated_version}} = Task.await(holder, 5_000)
    assert DateTime.after?(deadline, original.idle_deadline)
    assert {:ok, _, %{idle_deadline: ^deadline}} = Accounts.record_browser_activity(first)
    refute updated_version == original_version
    assert browser_token_version(first) == updated_version
  end

  test "activity queued behind an exclusive command cannot refresh an expired token",
       %{pool: pool, user: user} do
    token = due_browser_token!(user)
    parent = self()

    {:ok, {waiter, expired_version}} =
      Repo.transact(fn ->
        Access.lock!()
        %{rows: [[holder_backend]]} = Repo.query!("SELECT pg_backend_pid()")

        waiter =
          Task.async(fn ->
            concurrent_call(pool, parent, fn -> Accounts.record_browser_activity(token) end)
          end)

        waiter_pid = waiter.pid
        assert_receive {:ready, ^waiter_pid, waiter_backend}, 5_000
        refute waiter_backend == holder_backend
        send(waiter_pid, :start)
        assert_waiting_on_backend(waiter_backend, holder_backend)

        Repo.update_all(
          from(t in UserToken,
            where: t.context == "session" and t.token == ^token,
            update: [
              set: [
                expires_at:
                  fragment("date_trunc('second', statement_timestamp() AT TIME ZONE 'UTC')")
              ]
            ]
          ),
          [],
          log: false
        )

        {:ok, {waiter, browser_token_version(token)}}
      end)

    assert {:error, :expired} = Task.await(waiter, 5_000)
    assert browser_token_version(token) == expired_version
  end

  test "simultaneous magic-link consumption authenticates exactly one caller",
       %{pool: pool, user: user} do
    {token, row} = UserToken.build_email_token(user, "login")
    Repo.insert!(row)
    results = race(pool, 2, fn -> Accounts.login_user_by_magic_link(token) end)

    assert Enum.count(results, &match?({:ok, {%User{}, []}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :not_found})) == 1

    refute Repo.exists?(
             from t in UserToken, where: t.user_id == ^user.id and t.context == "login"
           )
  end

  test "shared attempt reservations enforce the limit and atomically reset an expired window",
       %{pool: pool, subject: subject} do
    results = race(pool, 12, fn -> AuthAttempts.allow?(:mfa, subject) end)
    assert Enum.count(results, & &1) == 10
    assert Enum.count(results, &(not &1)) == 2
    for _ <- 1..3, do: refute(AuthAttempts.allow?(:mfa, subject))
    key = attempt_key(:mfa, subject)

    assert %{rows: [[11]]} =
             Repo.query!("SELECT attempts FROM account_auth_attempts WHERE key = $1", [key])

    Repo.query!("UPDATE account_auth_attempts SET expires_at = $1 WHERE key = $2", [
      DateTime.add(DateTime.utc_now(:second), -1),
      key
    ])

    # Advance both durable and cached expiry when simulating the window end.
    Ixway.RateLimiter.block_until({:auth, key}, System.system_time(:millisecond) - 1)

    reset = race(pool, 12, fn -> AuthAttempts.allow?(:mfa, subject) end)
    assert Enum.count(reset, & &1) == 10
    assert Enum.count(reset, &(not &1)) == 2
  end

  test "shared account and recipient mail reservations enforce five deliveries on distinct committed connections",
       %{
         pool: pool,
         user: user
       } do
    results = race(pool, 12, fn -> AuthAttempts.allow_mail?(user.id, user.email) end)
    assert Enum.count(results, & &1) == 5
    assert Enum.count(results, &(not &1)) == 7
    refute AuthAttempts.allow_mail?(user.id, String.upcase(user.email))
  end

  test "five independent failed resend requests preserve the earlier delivered link while token capacity refuses the fifth",
       %{pool: pool, user: user} do
    {primary, _} = primary_session!(user)
    recipient = "changed-" <> user.email
    proposed = %{primary | email: recipient}
    previous_mailer = Application.fetch_env!(:ixway, Ixway.Mailer)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Mailer, previous_mailer) end)

    first =
      Ixway.AccountsFixtures.extract_user_token(fn url ->
        Accounts.deliver_user_update_email_instructions(proposed, user.email, url)
      end)

    {:ok, previous_query} =
      UserToken.verify_change_email_token_query(first, "change:#{user.email}")

    previous = Repo.one!(previous_query)
    hour_ago = DateTime.add(DateTime.utc_now(:second), -3600)
    Repo.update!(Ecto.Changeset.change(previous, inserted_at: hour_ago))
    recipient_key = attempt_key(:mail, recipient)
    cleanup_attempts([recipient_key])

    Repo.query!("UPDATE account_auth_attempts SET expires_at = $1 WHERE key = ANY($2::bytea[])", [
      hour_ago,
      [attempt_key(:mail_account, user.id), recipient_key]
    ])

    Application.put_env(:ixway, Ixway.Mailer,
      adapter: __MODULE__.BlockedMailAdapter,
      test_parent: self()
    )

    parent = self()

    tasks =
      for _ <- 1..5 do
        Task.async(fn ->
          concurrent_call(pool, parent, fn ->
            result = Accounts.deliver_user_update_email_instructions(proposed, user.email, & &1)
            send(parent, {:mail_request_completed, result})
            result
          end)
        end)
      end

    backends =
      for _ <- tasks do
        assert_receive {:ready, _pid, backend}, 5000
        backend
      end

    assert length(Enum.uniq(backends)) == 5
    Enum.each(tasks, &send(&1.pid, :start))

    delivering =
      for _ <- 1..4 do
        assert_receive {:mail_delivery_started, pid}, 5000
        pid
      end

    assert_receive {:mail_request_completed, {:error, :unavailable}}, 1000
    refute_receive {:mail_delivery_started, _}, 20

    assert Repo.aggregate(
             from(t in UserToken, where: t.user_id == ^user.id and like(t.context, "change:%")),
             :count
           ) == 5

    assert Repo.get!(UserToken, previous.id).inserted_at == hour_ago
    Enum.each(delivering, &send(&1, :fail_delivery))
    results = Task.await_many(tasks, 5000)
    assert Enum.count(results, &(&1 == {:error, :delivery_failed})) == 4
    assert Enum.count(results, &(&1 == {:error, :unavailable})) == 1
    assert Repo.one!(previous_query).id == previous.id
    assert {:ok, changed} = Accounts.update_user_email(primary, first)
    assert changed.email == recipient
  end

  test "concurrent replacement registration retains one pending identity and only one fresh link can admit it",
       %{
         pool: pool,
         user: user
       } do
    owner = admitted_owner!(user)
    scope = Scope.for_user(owner)
    email = "pending-#{Ecto.UUID.generate()}@example.com"
    {:ok, {initial, old_invite}} = Access.invite(scope, %{email: email})
    {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: old_invite})
    admission_cleanup(owner.id, pending.id, email)
    {old_magic, row} = UserToken.build_email_token(pending, "login")
    Repo.insert!(row)
    {:ok, _} = Admission.revoke_invitation(scope, initial.id)
    {:ok, {replacement, token}} = Access.invite(scope, %{email: email})

    registrations =
      race(pool, 2, fn -> Accounts.register_user(%{email: email, invitation_token: token}) end)

    assert Enum.all?(registrations, &match?({:ok, %User{status: "pending"}}, &1))
    assert Enum.map(registrations, fn {:ok, value} -> value.id end) |> Enum.uniq() == [pending.id]
    assert Repo.get!(User, pending.id).invitation_id == replacement.id
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(old_magic)
    {fresh, row} = UserToken.build_email_token(Repo.get!(User, pending.id), "login")
    Repo.insert!(row)
    accepted = race(pool, 2, fn -> Accounts.login_user_by_magic_link(fresh, :accept) end)
    assert Enum.count(accepted, &match?({:ok, {%User{status: "active"}, _}}, &1)) == 1
    assert Enum.count(accepted, &(&1 == {:error, :not_found})) == 1
    assert Repo.get!(Invitation, replacement.id).accepted_at
  end

  test "an acceptance waiting behind committed inviter revocation cannot activate its pending recipient",
       %{
         pool: pool,
         user: user
       } do
    owner = admitted_owner!(user)
    email = "revoked-#{Ecto.UUID.generate()}@example.com"
    {:ok, {invitation, token}} = Access.invite(Scope.for_user(owner), %{email: email})
    {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: token})
    admission_cleanup(owner.id, pending.id, email)
    {magic, row} = UserToken.build_email_token(pending, "login")
    Repo.insert!(row)
    parent = self()

    revoke =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)

        Repo.transact(fn ->
          Access.lock!()
          Repo.update!(Ecto.Changeset.change(Repo.get!(User, owner.id), role: "member"))
          send(parent, :inviter_changed)

          receive do
            :commit_revocation -> {:ok, :revoked}
          after
            3000 -> flunk("inviter revocation was not released")
          end
        end)
      end)

    assert_receive :inviter_changed

    accept =
      Task.async(fn ->
        Repo.put_dynamic_repo(pool)
        send(parent, :acceptance_started)
        result = Accounts.login_user_by_magic_link(magic, :accept)
        send(parent, :acceptance_completed)
        result
      end)

    assert_receive :acceptance_started
    refute_receive :acceptance_completed, 100
    send(revoke.pid, :commit_revocation)
    assert Task.await(revoke, 3000) == {:ok, :revoked}
    assert Task.await(accept, 3000) == {:error, :forbidden}
    assert Repo.get!(User, pending.id).status == "pending"
    assert is_nil(Repo.get!(Invitation, invitation.id).accepted_at)
  end

  defp admitted_owner!(user) do
    owner = Repo.update!(Ecto.Changeset.change(user, role: "owner"))
    {owner, _token} = primary_session!(owner)

    Repo.update_all(from(t in UserToken, where: t.id == ^owner.auth_session_id),
      set: [mfa_verified_at: DateTime.utc_now(:second)]
    )

    owner
  end

  defp cleanup_attempts(keys) do
    on_exit(fn ->
      {:ok, cleanup_pool} =
        Repo.start_link(name: nil, pool: DBConnection.ConnectionPool, pool_size: 1)

      previous = Repo.put_dynamic_repo(cleanup_pool)

      try do
        Repo.query!("DELETE FROM account_auth_attempts WHERE key = ANY($1::bytea[])", [keys])
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(cleanup_pool)
      end
    end)
  end

  defp admission_cleanup(owner_id, pending_id, email) do
    on_exit(fn ->
      {:ok, cleanup_pool} =
        Repo.start_link(name: nil, pool: DBConnection.ConnectionPool, pool_size: 1)

      previous = Repo.put_dynamic_repo(cleanup_pool)

      try do
        Repo.delete_all(from u in User, where: u.id == ^pending_id)
        Repo.delete_all(from i in Invitation, where: i.inviter_id == ^owner_id)

        Repo.delete_all(
          from a in Ixway.Accounts.AccessAudit, where: a.actor_id in ^[owner_id, pending_id]
        )

        Repo.query!("DELETE FROM account_auth_attempts WHERE key = $1", [
          attempt_key(:invitation, email)
        ])
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(cleanup_pool)
      end
    end)
  end

  defp primary_session!(user) do
    user = %{user | authenticated_at: DateTime.utc_now(:second), authenticated_method: "password"}
    {token, row} = UserToken.build_session_token(user)
    Repo.insert!(row)
    {primary, _} = Accounts.get_user_by_session_token(token)
    {primary, token}
  end

  defp due_browser_token!(user) do
    primary = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password"
    }

    token = Accounts.generate_user_session_token(primary)
    active_at = DateTime.add(DateTime.utc_now(:second), -2, :minute)
    Repo.update_all(from(t in UserToken, where: t.token == ^token), set: [active_at: active_at])
    token
  end

  # A redundant UPDATE changes the tuple even if both updates occurred in
  # the same second and wrote the same value.
  defp browser_token_version(token) do
    %{rows: [[version]]} =
      Repo.query!(
        "SELECT ctid::text FROM users_tokens WHERE context = 'session' AND token = $1",
        [token],
        log: false
      )

    version
  end

  defp assert_waiting_on_backend(waiter, holder, remaining \\ 300) do
    %{rows: [[blocking]]} = Repo.query!("SELECT pg_blocking_pids($1)", [waiter])

    if remaining == 0 or holder in blocking do
      assert holder in blocking
    else
      Process.sleep(10)
      assert_waiting_on_backend(waiter, holder, remaining - 1)
    end
  end

  defp race(pool, count, callback) do
    parent = self()

    tasks =
      Enum.map(1..count, fn _ ->
        Task.async(fn -> concurrent_call(pool, parent, callback) end)
      end)

    backends =
      Enum.map(tasks, fn _ ->
        assert_receive {:ready, _pid, backend}, 5000
        backend
      end)

    assert length(Enum.uniq(backends)) == count
    Enum.each(tasks, &send(&1.pid, :start))
    Task.await_many(tasks, 10_000)
  end

  defp concurrent_call(pool, parent, callback) do
    Repo.put_dynamic_repo(pool)

    Repo.checkout(fn ->
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
      send(parent, {:ready, self(), backend})

      receive do
        :start -> callback.()
      after
        5000 -> flunk("concurrent authentication was not released")
      end
    end)
  end

  defp attempt_key(kind, subject),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({kind, String.downcase(subject)}))
end
