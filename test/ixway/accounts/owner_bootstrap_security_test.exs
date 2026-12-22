defmodule Ixway.Accounts.OwnerBootstrapSecurityTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Accounts}
  alias Ixway.Accounts.{AccessAudit, MFA, Scope, User, UserToken}

  @disclosures ~w(people_read content_read export_aggregate export_content)a

  test "a new initial owner gets explicit persisted disclosure while authentication remains required" do
    email = unique_user_email()
    assert {:ok, owner} = Access.bootstrap_owner(email)
    assert owner.role == "owner" and owner.status == "active"
    assert disclosures(owner) == full_disclosures()
    assert disclosures(Repo.get!(User, owner.id)) == full_disclosures()
    refute owner.confirmed_at
    refute owner.totp_secret
    assert token_count(owner.id) == 0
    refute Access.allowed?(Scope.for_user(owner), :access_manage)
    refute Access.allowed?(Scope.for_user(owner), :export_content)

    scope = owner |> confirm_email(:sign_in) |> authenticated_fixture() |> Scope.for_user()
    assert Access.allowed?(scope, :access_manage)
    for action <- @disclosures, do: assert(Access.allowed?(scope, action))

    event = Repo.get_by!(AccessAudit, action: "owner.bootstrap", resource_id: owner.id)
    assert event.actor_type == "deployment_operator" and event.outcome == "allowed"
    assert event.access_version == owner.access_version
    assert {:error, :bootstrap_closed} = Access.bootstrap_owner(email)
  end

  test "bootstrap revokes fresh pending email capabilities and old sessions without losing credentials" do
    {user, secret, session, magic, proof} = credential_cohort("pending")
    assert disclosures(user) == no_disclosures()
    assert is_nil(user.invitation_id)
    assert Accounts.get_user_by_magic_link_token(magic).id == user.id
    refute Accounts.get_user_by_session_token(session)
    assert token_count(user.id) == 5

    assert {:ok, owner} = Access.bootstrap_owner(user.email)
    assert owner.id == user.id and owner.role == "owner" and owner.status == "active"
    assert owner.access_version == user.access_version + 1
    assert disclosures(owner) == full_disclosures()
    assert disclosures(Repo.get!(User, owner.id)) == full_disclosures()
    assert_credentials_preserved(user, owner)
    assert_old_proofs_revoked(user, session, magic, proof)
    scope = assert_fresh_login(owner, secret)
    for action <- @disclosures, do: assert(Access.allowed?(scope, action))
    assert {:error, :bootstrap_closed} = Access.bootstrap_owner(unique_user_email())
  end

  test "owner recovery never revives a suspended account's stored session or email proof" do
    {user, secret, session, magic, proof} = credential_cohort("suspended")
    refute Accounts.get_user_by_session_token(session)
    assert token_count(user.id) == 5

    assert {:ok, owner} = Access.recover_owner(user.email, "Reviewed owner account recovery")
    assert owner.id == user.id and owner.role == "owner" and owner.status == "active"
    assert owner.access_version == user.access_version + 1
    assert disclosures(owner) == disclosures(user)
    assert_credentials_preserved(user, owner)
    assert_old_proofs_revoked(user, session, magic, proof)
    assert_fresh_login(owner, secret)
  end

  test "existing-account recovery preserves every granted or denied disclosure capability" do
    for mask <- [0, 5, 15] do
      user = user_fixture(%{role: "member"})

      flags =
        @disclosures
        |> Enum.with_index()
        |> Map.new(fn {field, bit} -> {field, Bitwise.band(mask, Bitwise.bsl(1, bit)) != 0} end)

      user = Repo.update!(Ecto.Changeset.change(user, Map.put(flags, :status, "suspended")))

      assert {:ok, recovered} =
               Access.recover_owner(user.email, "Reviewed disclosure-preserving owner recovery")

      assert recovered.role == "owner" and recovered.status == "active"
      assert recovered.access_version == user.access_version + 1
      assert disclosures(recovered) == flags
      assert disclosures(Repo.get!(User, user.id)) == flags
      assert token_count(user.id) == 0
    end
  end

  test "recovery creating a new owner does not silently grant disclosure" do
    assert {:ok, recovered} =
             Access.recover_owner(unique_user_email(), "Reviewed new owner succession recovery")

    assert recovered.role == "owner" and recovered.status == "active"
    assert disclosures(recovered) == no_disclosures()
    assert disclosures(Repo.get!(User, recovered.id)) == no_disclosures()
  end

  test "later invited owners keep their explicit disclosure rather than inheriting bootstrap grants" do
    {:ok, initial} = Access.bootstrap_owner(unique_user_email())
    initial = initial |> confirm_email(:sign_in) |> authenticated_fixture()
    email = unique_user_email()

    assert {:ok, {_invitation, invite}} =
             Access.invite(Scope.for_user(initial), %{email: email, role: "owner"})

    assert {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: invite})
    admitted = pending |> confirm_email(:accept) |> authenticated_fixture()
    assert admitted.role == "owner" and admitted.status == "active"
    assert disclosures(admitted) == no_disclosures()
    scope = Scope.for_user(admitted)
    assert Access.allowed?(scope, :access_manage)
    for action <- @disclosures, do: refute(Access.allowed?(scope, action))
    assert disclosures(Repo.get!(User, initial.id)) == full_disclosures()
  end

  for operation <- [:bootstrap, :recovery] do
    @operation operation

    test "#{operation} activation, proof revocation and audit roll back together" do
      status = if @operation == :bootstrap, do: "pending", else: "suspended"
      {user, _secret, session, magic, _proof} = credential_cohort(status)
      token_ids = token_ids(user.id)
      audits = Repo.aggregate(AccessAudit, :count)

      assert {:error, :forced_rollback} =
               Repo.transaction(fn ->
                 assert {:ok, owner} = provision(@operation, user.email)
                 assert owner.role == "owner" and owner.status == "active"

                 expected =
                   if @operation == :bootstrap, do: full_disclosures(), else: disclosures(user)

                 assert disclosures(owner) == expected
                 assert token_count(user.id) == 0
                 Repo.rollback(:forced_rollback)
               end)

      restored = Repo.get!(User, user.id)
      assert restored.role == user.role and restored.status == user.status
      assert restored.access_version == user.access_version
      assert_credentials_preserved(user, restored)
      assert disclosures(restored) == disclosures(user)
      assert token_ids(user.id) == token_ids
      assert Accounts.get_user_by_magic_link_token(magic).id == user.id
      refute Accounts.get_user_by_session_token(session)
      assert Repo.aggregate(AccessAudit, :count) == audits

      # Rollback does not consume the one-use bootstrap or prevent recovery.
      assert {:ok, owner} = provision(@operation, user.email)
      assert owner.status == "active"
      assert token_count(user.id) == 0

      if @operation == :bootstrap,
        do: assert({:error, :bootstrap_closed} = Access.bootstrap_owner(unique_user_email()))
    end
  end

  defp credential_cohort(status) do
    user = user_fixture(Map.put(no_disclosures(), :role, "member")) |> set_password()
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    session = Repo.get!(UserToken, user.auth_session_id).token
    proof = :crypto.strong_rand_bytes(32)

    Repo.insert!(%UserToken{
      user_id: user.id,
      source_session_id: user.auth_session_id,
      context: "mfa_proof",
      token: :crypto.hash(:sha256, proof),
      authenticated_at: DateTime.utc_now(:second),
      authenticated_method: "password",
      mfa_verified_at: DateTime.utc_now(:second)
    })

    Repo.insert!(%UserToken{
      user_id: user.id,
      context: "totp_enrollment",
      token: MFA.encrypt(:crypto.strong_rand_bytes(20), user.id)
    })

    {_encoded, change} = UserToken.build_email_token(user, "change:" <> user.email)
    Repo.insert!(change)
    user = Repo.update!(Ecto.Changeset.change(user, status: status, invitation_id: nil))
    {magic, _hash} = generate_user_magic_link_token(user)
    {user, secret, session, magic, proof}
  end

  defp assert_credentials_preserved(before, after_provision) do
    assert after_provision.hashed_password == before.hashed_password
    assert after_provision.totp_secret == before.totp_secret
    assert after_provision.totp_last_step == before.totp_last_step
    assert after_provision.confirmed_at == before.confirmed_at
  end

  defp assert_old_proofs_revoked(user, session, magic, proof) do
    assert token_count(user.id) == 0
    refute Accounts.get_user_by_session_token(session)
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(magic)
    assert {:error, :inactive_account} = MFA.consume_proof(%{user | mfa_proof: proof})
    refute Accounts.generate_user_session_token(user)
  end

  defp assert_fresh_login(owner, secret) do
    primary = Accounts.get_user_by_email_and_password(owner.email, valid_user_password())
    assert primary.id == owner.id

    primary = %{
      primary
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password"
    }

    assert {:ok, verified} = MFA.authenticate(primary, MFA.code(secret))
    assert token = Accounts.generate_user_session_token(verified)
    assert {current, _} = Accounts.get_user_by_session_token(token)
    scope = Scope.for_user(current)
    assert Access.authorize(scope, :access_manage) == :ok
    scope
  end

  defp confirm_email(user, decision) do
    token = extract_user_token(&Accounts.deliver_login_instructions(user, &1))
    {:ok, {confirmed, _}} = Accounts.login_user_by_magic_link(token, decision)
    confirmed
  end

  defp disclosures(user), do: Map.take(user, @disclosures)
  defp full_disclosures, do: Map.new(@disclosures, &{&1, true})
  defp no_disclosures, do: Map.new(@disclosures, &{&1, false})

  defp token_count(id),
    do: Repo.aggregate(from(t in UserToken, where: t.user_id == ^id), :count)

  defp token_ids(id),
    do: Repo.all(from(t in UserToken, where: t.user_id == ^id, order_by: t.id, select: t.id))

  defp provision(:bootstrap, email), do: Access.bootstrap_owner(email)

  defp provision(:recovery, email),
    do: Access.recover_owner(email, "Reviewed atomic owner recovery")
end
