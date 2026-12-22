defmodule Ixway.Accounts.OIDCTest do
  use Ixway.DataCase, async: false
  import Ixway.OIDCFixtures
  alias Ixway.{Access, Accounts, Management}
  alias Ixway.Accounts.{AuthAttempts, ExternalIdentity, MFA, OIDC, Scope, User, UserToken}
  alias Ixway.Gateway.CodexAccounts

  setup do
    {f, user, binding} = external_user_fixture()
    %{fixture: f, user: user, binding: binding}
  end

  test "only a pre-bound subject signs in; email never links identities", %{
    binding: binding,
    user: user
  } do
    proof =
      proof_fixture(binding, %{"email" => "changed@example.invalid", "email_verified" => false})

    assert proof.id == user.id
    assert proof.email == user.email
    {:ok, attempt} = OIDC.begin_login("oidc")
    :ok = OIDC.consume_login(attempt, "oidc")

    assert {:error, :invalid_identity} =
             OIDC.finish_login(
               attempt,
               auth_fixture(
                 binding,
                 %{"sub" => "unbound-subject", "email" => user.email, "email_verified" => true}
               )
             )

    refute Accounts.generate_user_session_token(user)
    refute Accounts.generate_user_session_token(%{user | auth_session_id: "malformed"})
  end

  test "attempt is short lived, provider bound, consumed before exchange and never reused", %{
    binding: binding
  } do
    {:ok, attempt} = OIDC.begin_login("oidc")
    assert {:error, :invalid_identity} = OIDC.finish_login(attempt, auth_fixture(binding))
    assert {:error, :invalid_attempt} = OIDC.consume_login(attempt, "oidc_step_up")
    assert :ok = OIDC.consume_login(attempt, "oidc")
    assert {:error, :invalid_attempt} = OIDC.consume_login(attempt, "oidc")
    assert {:ok, _} = OIDC.finish_login(attempt, auth_fixture(binding))
    assert {:error, :invalid_identity} = OIDC.finish_login(attempt, auth_fixture(binding))
    {:ok, expired} = OIDC.begin_login("oidc")

    Repo.query!(
      "UPDATE oidc_login_attempts SET expires_at=timezone('utc',now())-interval '1 second'"
    )

    assert {:error, :invalid_attempt} = OIDC.consume_login(expired, "oidc")
  end

  test "malformed, cross-client and stale provider evidence is refused", %{binding: binding} do
    now = System.system_time(:second)
    claims = auth_fixture(binding).extra.raw_info.claims

    for change <- [
          %{"iss" => "https://other.invalid"},
          %{"sub" => ""},
          %{"aud" => "other-client"},
          %{"aud" => [binding["client_id"], "other-client"]},
          %{"azp" => "other-client"},
          %{"auth_time" => nil},
          %{"auth_time" => now + 1},
          %{"auth_time" => now - 7200},
          %{"auth_time" => now + 0.0},
          %{"exp" => now},
          %{"iat" => now + 60},
          %{"acr" => 2},
          %{"amr" => "otp"},
          %{"amr" => List.duplicate("otp", 17)}
        ] do
      assert {:error, :invalid_identity} = OIDC.evidence(Map.merge(claims, change)),
             inspect(change)
    end

    assert {:ok, _} =
             OIDC.evidence(
               Map.merge(claims, %{
                 "aud" => [binding["client_id"], "other"],
                 "azp" => binding["client_id"]
               })
             )
  end

  test "single-use proof and rotation preserve original evidence and expiry", %{binding: binding} do
    old = System.system_time(:second) - 3600
    assertion_expiry = old + 86_400
    proof = proof_fixture(binding, %{"auth_time" => old, "exp" => assertion_expiry})
    stored_proof = Repo.get_by!(UserToken, context: "oidc_proof")
    assert stored_proof.identity_evidence["assertion_expires_at"] == assertion_expiry
    assert stored_proof.identity_evidence["expires_at"] == old + 7200
    assert DateTime.to_unix(stored_proof.expires_at) == old + 7200

    token = Accounts.generate_user_session_token(proof)
    assert is_binary(token)
    refute Accounts.generate_user_session_token(proof)
    {user, _} = Accounts.get_user_by_session_token(token)
    scope = Scope.for_user(user)
    assert scope.authenticated_method == "oidc"
    assert Access.assured?(scope)
    assert DateTime.to_unix(scope.authenticated_at) == old
    assert is_nil(scope.mfa_verified_at)
    stored = Repo.get_by!(UserToken, token: token)

    forged = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password",
        mfa_verified_at: DateTime.utc_now(:second),
        auth_evidence: %{"acr" => "forged", "expires_at" => old + 999_999}
    }

    rotated = Accounts.generate_user_session_token(forged)
    second = Repo.get_by!(UserToken, token: rotated)
    assert second.authenticated_at == stored.authenticated_at
    assert second.identity_evidence == stored.identity_evidence
    assert second.expires_at == stored.expires_at
    assert DateTime.to_unix(second.expires_at) == old + 43_200
    assert second.authenticated_method == "oidc"
    assert is_nil(second.mfa_verified_at)
    refute Jason.encode!(stored.identity_evidence) =~ "access_token"
  end

  test "provider assertion expiry bounds browsing and proof redemption", %{binding: binding} do
    assertion_expiry = System.system_time(:second) + 300
    {token, user} = external_session_fixture(binding, %{"exp" => assertion_expiry})
    assert user.auth_evidence["expires_at"] == assertion_expiry
    assert user.auth_evidence["assertion_expires_at"] == assertion_expiry

    assert Repo.get_by!(UserToken, token: token).expires_at ==
             DateTime.from_unix!(assertion_expiry)

    for field <- [:inserted_at, :expires_at] do
      proof = proof_fixture(binding)
      stored = Repo.get_by!(UserToken, token: :crypto.hash(:sha256, proof.oidc_proof))

      Repo.update!(
        Ecto.Changeset.change(stored, [{field, DateTime.add(DateTime.utc_now(:second), -61)}])
      )

      refute Accounts.generate_user_session_token(proof)
    end
  end

  test "reusing provider authentication keeps its cap until the provider authenticates again", %{
    binding: binding
  } do
    now = System.system_time(:second)
    cached_auth = now - 3600

    for {auth, expiry} <- [
          {cached_auth, now + 86_400},
          {cached_auth, now + 90_000},
          {now, now + 90_000}
        ] do
      {token, _} = external_session_fixture(binding, %{"auth_time" => auth, "exp" => expiry})

      assert Repo.get_by!(UserToken, token: token).expires_at ==
               DateTime.from_unix!(auth + 43_200)
    end
  end

  test "step-up needs fresh trusted evidence while ordinary sign-in can browse", %{
    binding: binding
  } do
    for claims <- [%{"acr" => "password"}, %{"auth_time" => System.system_time(:second) - 61}] do
      {:ok, attempt} = OIDC.begin_login("oidc_step_up")
      assert :ok = OIDC.consume_login(attempt, "oidc_step_up")
      auth = %{auth_fixture(binding, claims) | provider: :oidc_step_up}
      assert {:error, :verification_required} = OIDC.finish_login(attempt, auth)
      assert {:error, :invalid_attempt} = OIDC.consume_login(attempt, "oidc_step_up")
      assert {_, %User{}} = external_session_fixture(binding, claims)
    end

    {:ok, attempt} = OIDC.begin_login("oidc_step_up")
    assert :ok = OIDC.consume_login(attempt, "oidc_step_up")
    assert {:error, :invalid_identity} = OIDC.finish_login(attempt, auth_fixture(binding))

    assert {:ok, proof} =
             OIDC.finish_login(attempt, %{auth_fixture(binding) | provider: :oidc_step_up})

    token = Accounts.generate_user_session_token(proof)
    assert {user, _} = Accounts.get_user_by_session_token(token)
    assert Access.assured?(Scope.for_user(user))
  end

  test "assurance requires explicitly trusted returned ACR and recent authentication", %{
    binding: binding
  } do
    for claims <- [
          %{"acr" => "1"},
          %{"acr" => nil}
        ] do
      {_, user} = external_session_fixture(binding, claims)
      refute Access.assured?(Scope.for_user(user))
      # Virtual fields cannot upgrade what the persisted session actually says.
      forged = %{
        user
        | authenticated_at: DateTime.utc_now(:second),
          auth_evidence: Map.put(user.auth_evidence, "acr", "urn:fixture:mfa")
      }

      refute Access.assured?(Scope.for_user(forged))
    end

    {_, user} = external_session_fixture(binding)
    Application.put_env(:ixway, OIDC, Keyword.put(OIDC.config(), :mfa_acrs, []))
    refute Access.assured?(Scope.for_user(user))
  end

  test "expired or reconfigured sessions cannot browse, rotate or authorize", %{binding: binding} do
    {token, user} = external_session_fixture(binding)

    Repo.update_all(from(t in UserToken, where: t.token == ^token),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    refute Accounts.get_user_by_session_token(token)
    refute Access.scope(user)
    refute Accounts.generate_user_session_token(user)
    {token, user} = external_session_fixture(binding)

    Application.put_env(
      :ixway,
      OIDC,
      Keyword.put(OIDC.config(), :client_id, "other-installation")
    )

    refute Accounts.get_user_by_session_token(token)
    refute Access.scope(user)
    refute Accounts.generate_user_session_token(user)
  end

  test "external accounts cannot gain a password, email-link login or local TOTP", %{
    binding: binding,
    user: user
  } do
    {_, signed_in} = external_session_fixture(binding)
    refute User.password_changeset(user, %{password: "a-long-enough-password"}).valid?
    refute User.email_changeset(user, %{email: "replacement@example.invalid"}).valid?

    assert {:error, _} =
             Accounts.update_user_password(signed_in, %{password: "a-long-enough-password"})

    assert {:error, :unavailable} = Accounts.deliver_login_instructions(user, & &1)
    {encoded, token} = UserToken.build_email_token(user, "login")
    Repo.insert!(token)
    assert {:error, :not_found} = Accounts.magic_link_login_preview(encoded)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(encoded)
    assert Repo.get_by(UserToken, token: token.token, context: "login")

    assert {:error, :forbidden} =
             MFA.begin_enrollment(
               Scope.for_user(signed_in),
               Ixway.AccountsFixtures.valid_user_password()
             )

    assert {:error, :invalid_code} = MFA.confirm_enrollment(Scope.for_user(signed_in), "000000")
    assert is_nil(Accounts.get_user!(user.id).totp_secret)
  end

  test "revocation is permanent, revisioned, idempotent and invalidates pending proof and sessions",
       %{fixture: f, binding: binding, user: user} do
    {token, signed_in} = external_session_fixture(binding)
    proof = proof_fixture(binding)

    attrs =
      Ixway.CodexAccountFixture.attrs(
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        System.system_time(:second) + 3600
      )

    assert {:ok, contribution} =
             Ixway.Codex.Accounts.import(Map.put(attrs, "contributor_user_id", user.id))

    payload = %{
      "operation_id" => Ecto.UUID.generate(),
      "directory_id" => binding["directory_id"],
      "expected_revision" => 1
    }

    assertion = directory_assertion(f, "directory.revoke", payload)
    assert {:ok, result} = Management.Directory.revoke(assertion, payload)
    assert {:ok, ^result} = Management.Directory.revoke(assertion, payload)
    assert result["identity_status"] == "revoked"
    assert result["revision"] == 2
    assert Accounts.get_user!(user.id).status == "suspended"
    assert Repo.get!(Ixway.Codex.Account, contribution.id).state == "paused"
    assert CodexAccounts.get(contribution.id).state == "paused"
    refute Accounts.get_user_by_session_token(token)
    refute Accounts.generate_user_session_token(signed_in)
    refute Accounts.generate_user_session_token(proof)
    refute Access.scope(signed_in)
    rebound = %{binding | "operation_id" => Ecto.UUID.generate()}

    assert {:error, :identity_reconciliation_required} =
             Management.Directory.bind(directory_assertion(f, "directory.bind", rebound), rebound)

    assert Repo.get_by!(ExternalIdentity, user_id: user.id).status == "revoked"

    assert_raise Postgrex.Error, ~r/revoked external identity cannot be reactivated/, fn ->
      Repo.query!("UPDATE users SET status='active' WHERE id=$1::text::uuid", [user.id])
    end
  end

  test "database refuses local credential insertion for an external account", %{user: user} do
    assert_raise Postgrex.Error, ~r/users_external_credentials/, fn ->
      Repo.query!("UPDATE users SET hashed_password='injected' WHERE id=$1::text::uuid", [user.id])
    end
  end

  test "database refuses relabeling an account as local", %{user: user} do
    assert_raise Postgrex.Error, ~r/account identity source is immutable/, fn ->
      Repo.query!("UPDATE users SET identity_source='local' WHERE id=$1::text::uuid", [user.id])
    end
  end

  test "database refuses changing a permanent subject binding", %{user: user} do
    assert_raise Postgrex.Error, ~r/external identity binding is immutable/, fn ->
      Repo.query!(
        "UPDATE external_identities SET subject='replacement',revision=revision+1 WHERE user_id=$1::text::uuid",
        [user.id]
      )
    end
  end

  test "database keeps the identity tombstone", %{user: user} do
    assert_raise Postgrex.Error, ~r/external identity tombstones cannot be deleted/, fn ->
      Repo.query!("DELETE FROM external_identities WHERE user_id=$1::text::uuid", [user.id])
    end
  end

  test "external session capacity preserves logout through an expired family member", %{
    binding: binding
  } do
    {token, user} = external_session_fixture(binding)
    stored = Repo.get_by!(UserToken, token: token)
    reissued = Accounts.generate_user_session_token(user, reissue: true)
    assert Repo.get_by!(UserToken, token: reissued).family_id == stored.family_id

    for _ <- 1..98 do
      Repo.insert!(%UserToken{
        token: :crypto.strong_rand_bytes(32),
        user_id: stored.user_id,
        context: "session",
        authenticated_method: "oidc",
        authenticated_at: stored.authenticated_at,
        expires_at: stored.expires_at,
        identity_evidence: stored.identity_evidence,
        external_identity_id: stored.external_identity_id,
        external_identity_revision: stored.external_identity_revision
      })
    end

    proof = proof_fixture(binding)
    refute Accounts.generate_user_session_token(proof)
    assert Accounts.get_user_by_session_token(token)

    Repo.update!(
      Ecto.Changeset.change(stored, active_at: DateTime.add(DateTime.utc_now(:second), -86_400))
    )

    admitted = Accounts.generate_user_session_token(proof)
    assert is_binary(admitted)
    assert Repo.get(UserToken, stored.id)
    refute Accounts.get_user_by_session_token(token)
    assert Accounts.get_user_by_session_token(reissued)

    another = proof_fixture(binding)
    refute Accounts.generate_user_session_token(another)
    assert Enum.sort(Accounts.delete_user_session_family(token)) == Enum.sort([token, reissued])
    refute Repo.get(UserToken, stored.id)
    refute Accounts.get_user_by_session_token(reissued)
    assert Accounts.get_user_by_session_token(admitted)

    Repo.update_all(
      from(t in UserToken, where: t.context == "session" and t.user_id == ^stored.user_id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    assert Accounts.generate_user_session_token(another)

    assert Repo.aggregate(
             from(t in UserToken, where: t.context == "session" and t.user_id == ^stored.user_id),
             :count
           ) == 1
  end

  test "directory caller cannot relabel, match by email, elevate a later member or change signed bytes",
       %{fixture: f, binding: binding, user: user} do
    for change <- [
          %{"email" => user.email},
          %{"initial_owner" => true},
          %{"client_id" => "other"},
          %{"directory_id" => binding["directory_id"]},
          %{"subject" => binding["subject"]}
        ] do
      payload = Map.merge(binding_payload(), change)

      assert {:error, :identity_reconciliation_required} =
               Management.Directory.bind(
                 directory_assertion(f, "directory.bind", payload),
                 payload
               )
    end

    payload = binding_payload()
    token = directory_assertion(f, "directory.bind", payload)

    assert {:error, :unauthenticated} =
             Management.Directory.bind(token, %{payload | "initial_owner" => true})

    assert {:ok, result} = Management.Directory.bind(token, payload)
    assert {:ok, ^result} = Management.Directory.bind(token, payload)
    assert Accounts.get_user!(result["user_id"]).role == "member"
  end

  # Inserts `count` rows for `source` (nil = no source). `state` is :pending,
  # :consumed (consumed, unfinished) or :finished. Later rows expire later.
  defp seed_attempts(prefix, count, state, source \\ nil) do
    key = source && AuthAttempts.source_key(source)

    {consumed, finished} =
      case state do
        :pending -> {"NULL", "NULL"}
        :consumed -> {"timezone('utc',now())", "NULL"}
        :finished -> {"timezone('utc',now())", "timezone('utc',now())"}
      end

    Repo.query!(
      """
      INSERT INTO oidc_login_attempts(token_hash,provider,expires_at,policy_revision,source_key,consumed_at,finished_at)
      SELECT sha256(($1 || n)::bytea),'oidc',timezone('utc',now())+interval '5 minutes'+n*interval '1 second',revision,$2,#{consumed},#{finished}
      FROM oidc_identity_policy, generate_series(1,#{count}) n WHERE singleton
      """,
      [prefix, key]
    )
  end

  defp attempts_count(prefix) do
    [[n]] =
      Repo.query!(
        "SELECT count(*) FROM oidc_login_attempts WHERE token_hash = ANY (SELECT sha256(($1 || n)::bytea) FROM generate_series(1,2000) n)",
        [prefix]
      ).rows

    n
  end

  defp source_count(source) do
    key = AuthAttempts.source_key(source)

    [[n]] =
      Repo.query!("SELECT count(*) FROM oidc_login_attempts WHERE source_key = $1", [key]).rows

    n
  end

  test "a full pending table makes room instead of refusing every new sign-in" do
    seed_attempts("f", 1000, :pending)

    assert {:ok, attempt} = OIDC.begin_login("oidc", {203, 0, 113, 1})
    assert [[1000]] = Repo.query!("SELECT count(*) FROM oidc_login_attempts").rows
    assert :ok = OIDC.consume_login(attempt, "oidc")

    # The oldest pending attempt was evicted.
    assert attempts_count("f") == 999

    assert [[0]] =
             Repo.query!(
               "SELECT count(*) FROM oidc_login_attempts WHERE token_hash = sha256('f1'::bytea)"
             ).rows
  end

  test "eviction never removes an attempt that was consumed and is awaiting its callback" do
    # Consumed-unfinished rows expire first, the worst case for an oldest-first policy.
    seed_attempts("c", 500, :consumed)
    seed_attempts("p", 400, :pending)
    seed_attempts("d", 100, :finished)

    for n <- 1..150, do: assert({:ok, _} = OIDC.begin_login("oidc", {198, 51, 100, n}))

    assert attempts_count("c") == 500
    # Finished rows went first, then the oldest pending ones.
    assert attempts_count("d") == 0
    assert [[1000]] = Repo.query!("SELECT count(*) FROM oidc_login_attempts").rows
  end

  test "protected rows alone filling the table refuse a start rather than evict them" do
    seed_attempts("c", 1000, :consumed)
    assert {:error, :unavailable} = OIDC.begin_login("oidc", {203, 0, 113, 1})
    assert attempts_count("c") == 1000
  end

  test "one source is capped and a flood mostly evicts its own attempts" do
    seed_attempts("v", 300, :pending, {192, 0, 2, 10})
    attacker = {203, 0, 113, 7}

    for _ <- 1..60, do: assert({:ok, _} = OIDC.begin_login("oidc", attacker))

    assert source_count(attacker) == 20
    assert attempts_count("v") == 300
    # Another source is unaffected, and an IPv6 host shares one /64 budget.
    assert {:ok, _} = OIDC.begin_login("oidc", {192, 0, 2, 11})

    for n <- 1..30,
        do: assert({:ok, _} = OIDC.begin_login("oidc", {0x2001, 0xDB8, 0, 1, 0, 0, 0, n}))

    assert source_count({0x2001, 0xDB8, 0, 1, 0, 0, 0, 1}) == 20
  end

  test "a flood past the global limit evicts the heaviest source first" do
    seed_attempts("a", 900, :pending, {203, 0, 113, 7})
    seed_attempts("b", 100, :pending, {192, 0, 2, 10})
    assert {:ok, _} = OIDC.begin_login("oidc", {198, 51, 100, 1})
    assert attempts_count("b") == 100
    assert attempts_count("a") <= 899
  end
end
