defmodule Ixway.Accounts.BrowserSessionTest do
  use Ixway.DataCase

  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{MFA, User, UserToken}
  alias Ixway.Operator.{SettingChange, SettingRestore, Settings, SettingsCache}

  import Ixway.AccountsFixtures

  @policy "security.browser_session_idle_minutes"

  # Settings writes publish into the node-wide settings cache, which the
  # sandbox rollback does not undo. Without this, a later test in the same VM
  # reads this module's last idle timeout instead of the default.
  setup do
    on_exit(fn -> SettingsCache.delete(@policy) end)
  end

  for offset <- [-2, 2] do
    test "fixture sessions stay current with a database clock offset of #{offset} seconds" do
      # Only the sandbox transaction sees the shifted session clock.
      Repo.query!("CREATE SCHEMA session_fixture_clock")

      Repo.query!("""
      CREATE FUNCTION session_fixture_clock.statement_timestamp() RETURNS timestamptz LANGUAGE sql
        AS $$ SELECT pg_catalog.statement_timestamp() + interval '#{unquote(offset)} seconds' $$
      """)

      Repo.query!(~s|SET LOCAL search_path TO session_fixture_clock, pg_catalog, "$user", public|)

      assert [[unquote(offset)]] ==
               Repo.query!("""
               SELECT extract(epoch FROM statement_timestamp() - pg_catalog.statement_timestamp())::int
               """).rows

      user = user_fixture()
      token = session(user)

      assert {:ok, ^user, times} = Accounts.browser_session(token.token)
      assert user.authenticated_at == user.mfa_verified_at
      refute DateTime.after?(user.authenticated_at, times.sampled_at)
      refute DateTime.after?(user.authenticated_at, DateTime.utc_now())
    end
  end

  test "issuance initializes activity and keeps browser lifetime separate from assurance" do
    user = user_fixture()
    session = Repo.get!(UserToken, user.auth_session_id)

    assert {:ok, ^user, times} = Accounts.browser_session(session.token)
    assert session.idle_timeout_minutes == 60
    assert times.idle_deadline == DateTime.add(session.active_at, 60, :minute)
    assert times.hard_deadline == DateTime.add(session.authenticated_at, 12, :hour)
    assert times.inserted_at == session.inserted_at
    assert %DateTime{time_zone: "Etc/UTC", microsecond: {_, 6}} = times.sampled_at
    assert DateTime.compare(times.sampled_at, session.active_at) != :lt
    assert {user, session.inserted_at} == Accounts.get_user_by_session_token(session.token)

    # A minute past the two-hour limit: the application's clock judges the age,
    # and the database's can run slightly ahead of it.
    authenticated_at = DateTime.add(db_now(), -121, :minute)
    Repo.update!(change(session, authenticated_at: authenticated_at))

    assert {:ok, current, _} = Accounts.browser_session(session.token)
    refute Accounts.sudo_mode?(current)
    refute current |> Access.scope() |> Access.assured?()
  end

  test "passive reads never refresh and interactive writes are persistently throttled" do
    session = user_fixture() |> session()
    last_active = DateTime.add(db_now(), -60, :second)
    Repo.update!(change(session, active_at: last_active))

    assert {:ok, _user, %{idle_deadline: passive_deadline}} =
             Accounts.browser_session(session.token)

    assert passive_deadline == DateTime.add(last_active, 60, :minute)
    assert Repo.reload!(session).active_at == last_active

    assert {:ok, _user, %{idle_deadline: extended_deadline, sampled_at: sampled_at}} =
             Accounts.record_browser_activity(session.token)

    refreshed = Repo.reload!(session)
    assert DateTime.after?(refreshed.active_at, last_active)
    assert DateTime.compare(sampled_at, refreshed.active_at) != :lt
    assert extended_deadline == DateTime.add(refreshed.active_at, 60, :minute)

    assert {:ok, _user, %{idle_deadline: ^extended_deadline}} =
             Accounts.record_browser_activity(session.token)

    assert Repo.reload!(session).active_at == refreshed.active_at
  end

  test "idle and hard deadlines terminate lookup, scope and activity at equality" do
    for limit <- [:idle, :hard] do
      user = user_fixture()
      session = session(user)
      scope = Access.scope(user)
      now = db_now()

      session =
        case limit do
          :idle ->
            Repo.update!(change(session, active_at: DateTime.add(now, -60, :minute)))

          :hard ->
            Repo.update!(
              change(session, expires_at: now, active_at: DateTime.add(now, -61, :second))
            )
        end

      assert {:error, :expired} = Accounts.browser_session(session.token)
      assert {:error, :expired} = Accounts.record_browser_activity(session.token)
      assert Accounts.expired_browser_session_account_id(session.token) == user.id
      refute Accounts.get_user_by_session_token(session.token)
      refute Access.refresh(scope)
      assert {0, nil} = Repo.update_all(UserToken.record_activity_query(session.token), [])
      assert Repo.reload!(session).active_at == session.active_at

      assert Repo.exists?(
               from(t in UserToken.expired_sessions_query(), where: t.id == ^session.id)
             )

      assert :ok = Accounts.delete_user_session_token(session.token)
      assert {:error, :invalid} = Accounts.browser_session(session.token)
      refute Accounts.expired_browser_session_account_id(session.token)
    end
  end

  test "terminal session cleanup excludes proofs and expired tokens on inactive accounts reveal no binding" do
    user = user_fixture()
    session = session(user)
    now = db_now()
    Repo.update!(change(session, expires_at: now))
    Repo.update!(change(user, status: "suspended"))

    assert {:error, :invalid} = Accounts.browser_session(session.token)
    refute Accounts.expired_browser_session_account_id(session.token)

    proof =
      Repo.insert!(%UserToken{
        context: "oidc_proof",
        user_id: user.id,
        token: :crypto.strong_rand_bytes(32),
        authenticated_at: now,
        expires_at: now
      })

    assert Repo.exists?(from(t in UserToken.expired_sessions_query(), where: t.id == ^session.id))
    refute Repo.exists?(from(t in UserToken.expired_sessions_query(), where: t.id == ^proof.id))
  end

  test "legacy nullable expiry keeps both age limits and ignores historical activity" do
    user = user_fixture()
    now = db_now()

    for field <- [:authenticated_at, :inserted_at] do
      {token, legacy} = UserToken.build_session_token(user)
      last_active = DateTime.add(now, -1, :day)
      legacy = Repo.insert!(%{legacy | expires_at: nil, active_at: last_active})

      assert {:ok, _user, %{idle_deadline: nil}} = Accounts.browser_session(token)
      assert {:ok, _user, %{idle_deadline: nil}} = Accounts.record_browser_activity(token)
      assert Repo.reload!(legacy).active_at == last_active

      legacy |> change(%{field => DateTime.add(now, -2, :hour)}) |> Repo.update!()
      assert {:error, :expired} = Accounts.browser_session(token)
    end
  end

  test "tightening, reset and restore leave already-issued limits durably shortened" do
    user = user_fixture(%{role: "owner"})

    assert {:ok, %{value: 240}} = Settings.put(@policy, 240)
    first = fresh_session(user)
    first = Repo.update!(change(first, active_at: DateTime.add(db_now(), -20, :minute)))
    assert {:ok, _user, _times} = Accounts.browser_session(first.token)

    assert {:ok, %{value: %{"value" => 15}}} = Settings.persist(@policy, 15, nil, "internal")
    assert {:error, :expired} = Accounts.browser_session(first.token)
    assert {:ok, %{value: 120}} = Settings.put(@policy, 120)
    assert {:error, :expired} = Accounts.record_browser_activity(first.token)

    raise_change =
      Repo.get_by!(SettingChange,
        setting_key: @policy,
        new_value: %{"value" => 120}
      )

    second = fresh_session(user)
    assert second.idle_timeout_minutes == 120
    assert {:ok, %{value: 60}} = Settings.reset(@policy)

    assert {:ok, %{value: 120}} =
             SettingRestore.restore_checked(
               Access.scope(user),
               raise_change.id,
               :after,
               Settings.revision(@policy),
               "settings_restore"
             )

    assert {:ok, _user, %{idle_deadline: deadline}} = Accounts.browser_session(second.token)
    assert deadline == DateTime.add(second.active_at, 60, :minute)
    assert fresh_session(user).idle_timeout_minutes == 120
  end

  test "MFA-derived and ordinary reissue retain source timing while a fresh proof adopts policy" do
    user = user_fixture()
    source = session(user)
    source = Repo.update!(change(source, active_at: DateTime.add(db_now(), -10, :minute)))
    assert {:ok, %{value: 120}} = Settings.put(@policy, 120)

    rotated_token = Accounts.generate_user_session_token(user, reissue: true)
    assert_rotation(source, Repo.get_by!(UserToken, token: rotated_token))

    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(change(user, totp_secret: MFA.encrypt(secret, user.id)))
    assert {:ok, proof} = MFA.authenticate(user, MFA.code(secret))

    token = Accounts.generate_user_session_token(%{proof | auth_session_id: nil})
    stepped_up = Repo.get_by!(UserToken, token: token)
    assert_rotation(source, stepped_up)
    refute Accounts.generate_user_session_token(proof)

    new = user |> authenticated_fixture() |> session()
    assert new.idle_timeout_minutes == 120
    assert DateTime.after?(new.active_at, source.active_at)
  end

  test "logout from either a predecessor or its ordinary MFA continuation ends both" do
    for logout_from <- [:predecessor, :continuation] do
      user = user_fixture()
      predecessor = session(user)

      if logout_from == :predecessor,
        do: Repo.update!(change(predecessor, family_id: nil))

      secret = :crypto.strong_rand_bytes(20)
      user = Repo.update!(change(user, totp_secret: MFA.encrypt(secret, user.id)))
      assert {:ok, proof} = MFA.authenticate(user, MFA.code(secret))

      # The browser passes only the welcome option. The proof retains the
      # validated source even if the supplied account omits its virtual ID.
      assert {:ok, {continuation_token, false}} =
               Accounts.issue_browser_session(%{proof | auth_session_id: nil}, welcome: true)

      predecessor = Repo.reload!(predecessor)
      continuation = Repo.get_by!(UserToken, token: continuation_token)
      assert predecessor.family_id
      assert continuation.family_id == predecessor.family_id
      assert Repo.get!(User, user.id).welcome_pending

      fresh = user |> authenticated_fixture() |> session()
      refute fresh.family_id == predecessor.family_id

      logout_token =
        if logout_from == :predecessor, do: predecessor.token, else: continuation.token

      ended = Accounts.delete_user_session_family(logout_token)

      assert MapSet.new(ended) == MapSet.new([predecessor.token, continuation.token])
      assert {:error, :invalid} = Accounts.browser_session(predecessor.token)
      assert {:error, :invalid} = Accounts.browser_session(continuation.token)
      assert {:ok, _, _} = Accounts.browser_session(fresh.token)
    end
  end

  test "preset cast and writes retain integer values" do
    for preset <- [15, 30, 60, 120, 240] do
      assert {:ok, ^preset} = Settings.cast(@policy, Integer.to_string(preset))
      assert {:ok, ^preset} = Settings.cast(@policy, preset)
    end

    for invalid <- [0, 20, 60.0, nil] do
      assert {:error, :invalid_value} = Settings.put(@policy, invalid)
    end
  end

  defp session(user), do: Repo.get!(UserToken, user.auth_session_id)

  defp fresh_session(user) do
    fresh = %{
      Repo.get!(User, user.id)
      | authenticated_at: db_now(),
        authenticated_method: "magic_link"
    }

    token = Accounts.generate_user_session_token(fresh)
    Repo.get_by!(UserToken, token: token)
  end

  defp assert_rotation(source, derived) do
    assert derived.authenticated_at == source.authenticated_at
    assert derived.expires_at == source.expires_at
    assert derived.active_at == source.active_at
    assert derived.idle_timeout_minutes == source.idle_timeout_minutes
    assert derived.idle_policy_revision == source.idle_policy_revision
  end

  defp db_now do
    %{rows: [[now]]} =
      Repo.query!("SELECT date_trunc('second', statement_timestamp() AT TIME ZONE 'UTC')")

    now |> NaiveDateTime.truncate(:second) |> DateTime.from_naive!("Etc/UTC")
  end
end
