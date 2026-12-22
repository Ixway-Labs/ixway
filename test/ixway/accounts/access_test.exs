defmodule Ixway.Accounts.AccessTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Accounts, Execution}

  alias Ixway.Accounts.{
    AccessGrant,
    Admission,
    AuthAttempts,
    Invitation,
    MFA,
    Scope,
    User,
    UserToken
  }

  setup do
    owner =
      user_fixture(%{
        role: "owner",
        people_read: false,
        content_read: false,
        export_aggregate: false,
        export_content: false
      })

    {:ok, project} =
      Execution.create_project(%{
        slug: "identity-#{System.unique_integer([:positive])}",
        name: "Identity tests"
      })

    %{owner: owner, scope: Scope.for_user(owner), project: project}
  end

  test "denied access changes persist a sanitized audit for a known revoked caller", %{
    owner: owner,
    scope: scope
  } do
    Repo.update!(Ecto.Changeset.change(owner, status: "suspended"))

    assert {:error, :forbidden} =
             Access.update_user(
               scope,
               owner.id,
               %{role: "owner", email: "private@example.com"},
               owner.access_version
             )

    event =
      Repo.one!(
        from a in Ixway.Accounts.AccessAudit,
          where: a.actor_id == ^owner.id and a.action == "access_change" and a.outcome == "denied"
      )

    assert event.actor_type == "human"
    assert event.access_version == scope.access_version
    assert event.metadata == %{"reason" => "forbidden", "version" => scope.access_version}
    refute Jason.encode!(event.metadata) =~ "private@example.com"
  end

  test "ownership grants admission but never implicit people, content or export disclosure", %{
    scope: scope,
    project: p
  } do
    assert Access.allowed?(scope, :access_manage)
    assert Access.allowed?(scope, :aggregate_read, p.id)

    for action <- [:people_read, :content_read, :export_aggregate, :export_content],
        do: refute(Access.allowed?(scope, action, p.id))
  end

  test "project policy edits preserve a read population while disablement still revokes it", %{
    scope: scope,
    project: project
  } do
    {:ok, _other} =
      Execution.create_project(%{
        name: "Another project",
        slug: "stable-population-#{System.unique_integer([:positive])}"
      })

    snapshot = Ixway.Query.Scope.for_caller(scope)
    assert project.id in snapshot.projects

    assert {:ok, updated} =
             Execution.update_project(scope, project.id, %{
               revision: project.revision,
               credential_rpm_limit: 12
             })

    assert Ixway.Query.Scope.current?(snapshot)
    assert Ixway.Query.Scope.for_caller(scope).projects == snapshot.projects

    assert {:ok, _disabled} =
             Execution.update_project(scope, project.id, %{
               revision: updated.revision,
               status: "disabled"
             })

    refute Ixway.Query.Scope.current?(snapshot)
    refute project.id in Access.projects(scope, :query_read)
  end

  test "operator cannot admit accounts or delegate ownership", %{project: p} do
    operator = user_fixture(%{role: "operator"}) |> Scope.for_user()
    assert Access.allowed?(operator, :maintenance_run)
    refute Access.allowed?(operator, :access_manage)

    assert {:error, :forbidden} =
             Access.invite(operator, %{email: unique_user_email(), role: "owner"})

    assert {:error, :forbidden} =
             Access.invite(operator, %{email: unique_user_email(), project_id: p.id})
  end

  test "an operator's explicit project administration grant applies only to that project", %{
    project: project
  } do
    operator = user_fixture(%{role: "operator"})
    caller = Scope.for_user(operator)

    refute Access.allowed?(caller, :access_manage, project.id)
    grant = grant!(operator, project, "project_admin")

    assert Access.allowed?(caller, :access_manage, project.id)
    refute Access.allowed?(caller, :access_manage)
    refute Access.allowed?(caller, :access_manage, Ecto.UUID.generate())

    assert {:ok, {_invitation, _token}} =
             Access.invite(caller, %{
               email: unique_user_email(),
               project_id: project.id,
               role: "member"
             })

    assert {:error, :forbidden} =
             Access.invite(caller, %{
               email: unique_user_email(),
               project_id: project.id,
               role: "owner"
             })

    Repo.delete!(grant)
    refute Access.allowed?(caller, :access_manage, project.id)
  end

  test "nil, suspended, deleted, forged roles and client attributes grant nothing", %{project: p} do
    member = user_fixture(%{role: "member", people_read: false, content_read: false})

    forged = %Scope{
      user: %{member | role: "owner"},
      role: "owner",
      permissions: MapSet.new(Access.actions()),
      project_grants: [%AccessGrant{project_id: p.id, role: "project_admin"}]
    }

    refute Access.allowed?(forged, :access_manage)
    refute Access.allowed?(forged, :aggregate_read, p.id)
    refute Access.allowed?(nil, :query_read)
    Repo.update!(Ecto.Changeset.change(member, status: "suspended"))
    refute Access.scope(member)
    refute Access.allowed?(forged, :query_read)
  end

  test "a forged recent timestamp cannot replace persisted session assurance", %{owner: owner} do
    scope =
      Scope.for_user(%{
        Repo.get!(User, owner.id)
        | authenticated_at: DateTime.utc_now(:second),
          mfa_verified_at: DateTime.utc_now(:second)
      })

    refute Access.assured?(scope)
    refute Access.allowed?(scope, :access_manage)
    assert Access.delegation_allowed?(scope, nil)
  end

  test "both persisted primary authentication and MFA must be within the two-hour session", %{
    scope: scope
  } do
    old = DateTime.add(DateTime.utc_now(:second), -7201, :second)

    Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
      set: [mfa_verified_at: old]
    )

    refute Access.allowed?(scope, :access_manage)

    Repo.update_all(from(t in UserToken, where: t.id == ^scope.auth_session_id),
      set: [mfa_verified_at: DateTime.utc_now(:second), authenticated_at: old]
    )

    refute Access.allowed?(scope, :access_manage)
  end

  test "project roles apply only inside their explicit active unexpired project", %{project: p} do
    member =
      user_fixture(%{role: "member", people_read: false, content_read: false, self_content: true})

    grant!(member, p, "member")
    scope = Scope.for_user(member)
    assert Access.projects(scope, :query_read) == [p.id]
    assert Access.self_projects(scope) == [p.id]
    assert Access.allowed?(scope, :credential_issue, p.id)
    refute Access.allowed?(scope, :aggregate_read, p.id)
    refute Access.allowed?(scope, :content_read, p.id)
    refute Access.allowed?(scope, :project_configure, p.id)
    refute Access.allowed?(scope, :credential_issue, Ecto.UUID.generate())
    Repo.update_all(AccessGrant, set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)])
    assert Access.projects(scope, :query_read) == []
  end

  test "analysts receive aggregate read only and people/content remain explicit", %{project: p} do
    analyst = user_fixture(%{role: "member", people_read: true, content_read: true})
    grant!(analyst, p, "analyst")
    scope = Scope.for_user(analyst)
    assert Access.allowed?(scope, :aggregate_read, p.id)
    refute Access.allowed?(scope, :content_read, p.id)
    refute Access.allowed?(scope, :people_read, p.id)
    refute Access.allowed?(scope, :credential_issue, p.id)
  end

  test "project disablement closes read and credential admission while owners can recover its configuration",
       %{scope: scope, project: p} do
    Repo.update!(Ecto.Changeset.change(p, status: "disabled"))
    refute Access.allowed?(scope, :aggregate_read, p.id)
    refute Access.allowed?(scope, :credential_issue, p.id)
    assert Access.allowed?(scope, :project_configure, p.id)
  end

  test "project admins cannot delegate global roles, foreign projects, disclosure or longer expiry",
       %{project: p} do
    admin = user_fixture(%{role: "member"})
    expiry = DateTime.add(DateTime.utc_now(:second), 3600)
    grant!(admin, p, "project_admin", %{expires_at: expiry})
    scope = Scope.for_user(admin)
    target = user_fixture(%{role: "member"})

    assert {:error, :forbidden} =
             Access.put_grant(scope, target.id, %{project_id: p.id, role: "owner"})

    assert {:error, :forbidden} =
             Access.put_grant(scope, target.id, %{project_id: p.id, content_read: true})

    for representation <- ["true", "1"] do
      assert {:error, :forbidden} =
               Access.put_grant(scope, target.id, %{
                 project_id: p.id,
                 content_read: representation
               })

      assert {:error, :forbidden} =
               Access.invite(scope, %{
                 email: unique_user_email(),
                 project_id: p.id,
                 content_read: representation
               })
    end

    assert {:error, :forbidden} =
             Access.put_grant(scope, target.id, %{
               project_id: p.id,
               expires_at: DateTime.add(expiry, 1)
             })

    assert {:error, :forbidden} =
             Access.put_grant(scope, target.id, %{project_id: Ecto.UUID.generate()})

    assert {:ok, _} = Access.put_grant(scope, target.id, %{project_id: p.id, expires_at: expiry})
  end

  test "grant edits and deletions require current versions and old forms cannot resurrect a revoked grant",
       %{scope: scope, project: p} do
    user = user_fixture(%{role: "member"})
    assert {:ok, grant} = Access.put_grant(scope, user.id, %{project_id: p.id})

    assert {:error, :stale_version} =
             Access.put_grant(scope, user.id, %{project_id: p.id, role: "analyst"})

    assert {:ok, changed} =
             Access.put_grant(
               scope,
               user.id,
               %{project_id: p.id, role: "analyst"},
               grant.lock_version
             )

    assert {:error, :stale_version} = Access.revoke_grant(scope, grant.id, grant.lock_version)
    assert {:ok, _} = Access.revoke_grant(scope, changed.id, changed.lock_version)

    assert {:error, :stale_version} =
             Access.put_grant(scope, user.id, %{project_id: p.id}, grant.lock_version)

    assert Access.projects(Scope.for_user(user), :aggregate_read) == []
  end

  test "partial grant edits cannot retain unheld disclosure while widening population or lifetime",
       %{scope: owner_scope, project: project} do
    admin = user_fixture(%{role: "member"})
    ceiling = DateTime.add(DateTime.utc_now(:second), 3600)
    grant!(admin, project, "project_admin", %{expires_at: ceiling})
    caller = Scope.for_user(admin)

    for field <- ~w(people_read content_read export_aggregate export_content)a,
        change <- [:role, :extend, :renew_expired] do
      recipient = user_fixture(%{role: "member"})
      seconds = if change == :renew_expired, do: -1, else: 60
      original_expiry = DateTime.add(DateTime.utc_now(:second), seconds)

      attrs = %{project_id: project.id, role: "member", expires_at: original_expiry}

      assert {:ok, grant} =
               Access.put_grant(owner_scope, recipient.id, Map.put(attrs, field, true))

      partial =
        if change == :role,
          do: %{project_id: project.id, role: "analyst"},
          else: %{
            project_id: project.id,
            expires_at: DateTime.add(DateTime.utc_now(:second), 1200)
          }

      assert {:error, :forbidden} =
               Access.put_grant(caller, recipient.id, partial, grant.lock_version)

      saved = Repo.get!(AccessGrant, grant.id)
      assert Map.get(saved, field)
      assert saved.role == "member"
      assert saved.expires_at == original_expiry
      assert saved.lock_version == grant.lock_version

      # A partial edit becomes delegable when it explicitly removes the
      # disclosure the administrator does not hold.
      assert {:ok, reduced} =
               Access.put_grant(
                 caller,
                 recipient.id,
                 Map.put(partial, field, false),
                 grant.lock_version
               )

      refute Map.get(reduced, field)
    end
  end

  test "effective grant checks preserve held disclosure and existing bounded expiry on partial edits",
       %{scope: owner_scope, project: project} do
    admin = user_fixture(%{role: "member"})
    ceiling = DateTime.add(DateTime.utc_now(:second), 3600)

    disclosures =
      Map.new(~w(people_read content_read export_aggregate export_content)a, &{&1, true})

    grant!(admin, project, "project_admin", Map.put(disclosures, :expires_at, ceiling))
    recipient = user_fixture(%{role: "member"})
    expiry = DateTime.add(DateTime.utc_now(:second), 600)

    assert {:ok, grant} =
             Access.put_grant(
               owner_scope,
               recipient.id,
               Map.merge(disclosures, %{project_id: project.id, expires_at: expiry})
             )

    assert {:ok, updated} =
             Access.put_grant(
               Scope.for_user(admin),
               recipient.id,
               %{project_id: project.id, role: "analyst"},
               grant.lock_version
             )

    assert updated.role == "analyst"
    assert updated.expires_at == expiry
    assert Enum.all?(Map.keys(disclosures), &Map.get(updated, &1))
  end

  test "last-owner protection serializes status and role changes", %{scope: scope, owner: owner} do
    assert {:error, :last_owner} =
             Access.update_user(scope, owner.id, %{role: "member"}, owner.access_version)

    assert {:error, :self_deactivation} =
             Access.update_user(scope, owner.id, %{status: "suspended"}, owner.access_version)

    assert {:error, :last_owner} =
             Access.update_user(
               Access.deployment_operator(),
               owner.id,
               %{status: "suspended"},
               owner.access_version
             )

    other = user_fixture(%{role: "owner"})

    assert {:ok, _} =
             Access.update_user(scope, other.id, %{status: "suspended"}, other.access_version)

    assert {:error, :stale_version} =
             Access.update_user(scope, other.id, %{status: "active"}, other.access_version)
  end

  test "suspension invalidates every login session and denies fresh and cached caller scopes", %{
    scope: scope
  } do
    user = user_fixture(%{role: "member"})
    token = Accounts.generate_user_session_token(user)
    cached = Scope.for_user(user)

    assert {:ok, suspended} =
             Access.update_user(scope, user.id, %{status: "suspended"}, user.access_version)

    refute Accounts.get_user_by_session_token(token)
    refute Access.refresh(cached)
    refute Access.allowed?(cached, :query_read)
    refute Repo.exists?(from t in UserToken, where: t.user_id == ^suspended.id)
    refute Accounts.generate_user_session_token(user)

    assert {:ok, _} =
             Access.update_user(scope, user.id, %{status: "active"}, suspended.access_version)

    refute Accounts.get_user_by_session_token(token)
  end

  test "public enrollment requires a matching invitation and ignores submitted admission/role/assurance fields",
       %{scope: scope, project: p} do
    email = unique_user_email()

    assert {:error, :invitation_required} =
             Accounts.register_user(%{email: email, role: "owner", status: "active"})

    assert {:ok, {invite, token}} =
             Access.invite(scope, %{email: email, project_id: p.id, role: "analyst"})

    refute invite.token_hash == token

    assert {:error, :invitation_required} =
             Accounts.register_user(%{email: unique_user_email(), invitation_token: token})

    assert {:ok, pending} =
             Accounts.register_user(%{
               email: email,
               invitation_token: token,
               role: "owner",
               status: "active",
               content_read: true
             })

    assert pending.status == "pending" and pending.role == "member"
    refute pending.content_read
    refute Access.scope(pending)
    assert is_nil(Repo.get!(Invitation, invite.id).accepted_at)
    {magic, _} = generate_user_magic_link_token(pending)
    assert {:ok, {active, _}} = Accounts.login_user_by_magic_link(magic, :accept)
    assert active.status == "active" and active.role == "member" and active.confirmed_at
    assert Repo.get_by!(AccessGrant, user_id: active.id, project_id: p.id).role == "analyst"
    assert Repo.get!(Invitation, invite.id).accepted_at
    assert {:error, :not_found} = Accounts.login_user_by_magic_link(magic, :accept)
    assert {:error, :invalid_invitation} = Access.accept_invitation(Scope.for_user(active), token)
  end

  test "invitation acceptance rechecks current inviter status, project role and grant expiry", %{
    project: p
  } do
    for change <- [:suspended, :expired, :revoked, :demoted] do
      admin = user_fixture(%{role: "member"})
      grant = grant!(admin, p, "project_admin")
      email = unique_user_email()

      assert {:ok, {_invitation, token}} =
               Access.invite(Scope.for_user(admin), %{email: email, project_id: p.id})

      assert {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: token})

      case change do
        :suspended ->
          Repo.update!(Ecto.Changeset.change(admin, status: "suspended"))

        :expired ->
          Repo.update!(
            Ecto.Changeset.change(grant, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
          )

        :revoked ->
          Repo.delete!(grant)

        :demoted ->
          Repo.update!(Ecto.Changeset.change(grant, role: "member"))
      end

      {magic, _} = generate_user_magic_link_token(pending)
      assert {:error, _} = Accounts.login_user_by_magic_link(magic, :accept)
      assert Repo.get!(User, pending.id).status == "pending"
      refute Repo.get_by(AccessGrant, user_id: pending.id)
    end
  end

  test "invites survive ordinary MFA expiry but require current delegation policy", %{
    scope: scope,
    project: p
  } do
    email = unique_user_email()
    assert {:ok, {_invite, token}} = Access.invite(scope, %{email: email, project_id: p.id})
    Repo.delete_all(from t in UserToken, where: t.user_id == ^scope.actor_id)
    assert {:ok, pending} = Accounts.register_user(%{email: email, invitation_token: token})
    {magic, _} = generate_user_magic_link_token(pending)
    assert {:ok, {%User{status: "active"}, _}} = Accounts.login_user_by_magic_link(magic, :accept)
  end

  test "existing owners can accept project membership without silently demoting the last owner",
       %{scope: scope, owner: owner, project: p} do
    assert {:ok, {_invite, token}} =
             Access.invite(scope, %{email: owner.email, project_id: p.id, role: "analyst"})

    assert {:ok, updated} = Access.accept_invitation(scope, token)
    assert updated.role == "owner" and updated.status == "active"
    assert {:ok, {_invite, token}} = Access.invite(scope, %{email: owner.email, role: "member"})
    assert {:error, :already_admitted} = Access.accept_invitation(Scope.for_user(owner), token)
    assert Repo.get!(User, owner.id).role == "owner"
  end

  test "revoked or expired invitations cannot admit accounts", %{scope: scope} do
    for state <- [:revoked, :expired] do
      email = unique_user_email()
      assert {:ok, {invite, token}} = Access.invite(scope, %{email: email})

      case state do
        :revoked ->
          assert {:ok, _} = Admission.revoke_invitation(scope, invite.id)

        :expired ->
          Repo.update!(
            Ecto.Changeset.change(invite, expires_at: DateTime.add(DateTime.utc_now(:second), -1))
          )
      end

      assert {:error, :invitation_required} =
               Accounts.register_user(%{email: email, invitation_token: token})
    end
  end

  test "TOTP enrollment requires recent persisted primary authentication, valid code and nonreplayed verification",
       %{owner: owner} do
    user = %{
      Repo.get!(User, owner.id)
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password"
    }

    token = Accounts.generate_user_session_token(user)
    {user, _} = Accounts.get_user_by_session_token(token)
    original_session = Repo.get!(UserToken, user.auth_session_id)
    previous_activity = DateTime.add(DateTime.utc_now(:second), -90)
    Repo.update!(Ecto.Changeset.change(original_session, active_at: previous_activity))

    scope = Scope.for_user(user)
    refute Access.assured?(scope)
    assert {:ok, enrollment} = MFA.begin_enrollment(scope, valid_user_password())
    secret = Base.decode32!(enrollment.secret, padding: false)
    assert {:error, :invalid_code} = MFA.confirm_enrollment(scope, "wrong")
    enrollment_code = MFA.code(secret)
    assert {:ok, user} = MFA.confirm_enrollment(scope, enrollment_code)
    token = Accounts.generate_user_session_token(user)
    {verified, _} = Accounts.get_user_by_session_token(token)
    replacement = Repo.get!(UserToken, verified.auth_session_id)
    assert replacement.active_at == previous_activity
    assert replacement.expires_at == original_session.expires_at
    assert replacement.idle_policy_revision == original_session.idle_policy_revision
    assert Access.assured?(Scope.for_user(verified))
    assert {:error, :invalid_code} = MFA.authenticate(verified, enrollment_code)

    assert {:ok, proof} =
             MFA.authenticate(verified, MFA.code(secret, System.system_time(:second) + 30))

    new_token = Accounts.generate_user_session_token(proof)
    {new_user, _} = Accounts.get_user_by_session_token(new_token)
    assert Access.assured?(Scope.for_user(new_user))
    replay = Accounts.generate_user_session_token(%{proof | auth_session_id: nil})
    refute replay
    assert MFA.key_id(Repo.get!(User, user.id).totp_secret) != "legacy"
    assert {:error, _} = MFA.decrypt(Repo.get!(User, user.id).totp_secret, Ecto.UUID.generate())
  end

  test "TOTP is throttled across attempts even when verification transactions fail", %{
    owner: owner
  } do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))
    for _ <- 1..10, do: assert({:error, :invalid_code} = MFA.authenticate(user, "wrong"))
    assert {:error, :invalid_code} = MFA.authenticate(user, MFA.code(secret))
    assert Repo.get!(User, user.id).totp_last_step == nil
  end

  test "MFA step-up rejects a revoked, expired or wrong-owner source session without consuming the code",
       %{owner: owner} do
    for state <- [:revoked, :expired, :wrong_owner, :malformed] do
      user = user_fixture()
      secret = :crypto.strong_rand_bytes(20)
      user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))

      supplied =
        case state do
          :revoked ->
            Repo.delete!(Repo.get!(UserToken, user.auth_session_id))
            user

          :expired ->
            Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
              set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
            )

            user

          :wrong_owner ->
            %{user | auth_session_id: owner.auth_session_id}

          :malformed ->
            %{user | auth_session_id: "not-a-session-id"}
        end

      assert {:error, :invalid_code} = MFA.authenticate(supplied, MFA.code(secret))
      assert Repo.get!(User, user.id).totp_last_step == nil

      refute Repo.exists?(
               from t in UserToken, where: t.user_id == ^user.id and t.context == "mfa_proof"
             )

      refute Accounts.generate_user_session_token(supplied)
    end
  end

  test "MFA step-up reads primary assurance from its session and fresh login preserves its verified primary",
       %{owner: owner} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))
    old = DateTime.add(DateTime.utc_now(:second), -601, :second)

    Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
      set: [authenticated_at: old, authenticated_method: "magic_link"]
    )

    supplied = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password"
    }

    assert {:ok, proof} = MFA.authenticate(supplied, MFA.code(secret))
    assert proof.authenticated_at == old
    assert proof.authenticated_method == "magic_link"

    token =
      Accounts.generate_user_session_token(%{
        proof
        | authenticated_at: DateTime.utc_now(:second),
          authenticated_method: "password",
          auth_session_id: nil
      })

    {stepped_up, _} = Accounts.get_user_by_session_token(token)
    refute Access.assured?(Scope.for_user(stepped_up))

    fresh_login = %{
      Repo.get!(User, user.id)
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "password"
    }

    assert {:ok, proof} =
             MFA.authenticate(fresh_login, MFA.code(secret, System.system_time(:second) + 30))

    token = Accounts.generate_user_session_token(proof)
    {signed_in, _} = Accounts.get_user_by_session_token(token)
    assert Access.assured?(Scope.for_user(signed_in))
  end

  test "an MFA step-up proof cannot outlive its revoked or expired source even if virtual fields are removed" do
    for state <- [:revoked, :expired] do
      user = user_fixture()
      source = Repo.get!(UserToken, user.auth_session_id)
      secret = :crypto.strong_rand_bytes(20)
      user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
      assert {:ok, proof} = MFA.authenticate(user, MFA.code(secret))
      saved = Repo.get_by!(UserToken, user_id: user.id, context: "mfa_proof")
      assert saved.source_session_id == source.id
      assert saved.authenticated_at == source.authenticated_at
      assert saved.authenticated_method == source.authenticated_method

      case state do
        :revoked ->
          assert :ok = Accounts.delete_user_session_token(source.token)
          refute Repo.get(UserToken, saved.id)

        :expired ->
          Repo.update!(
            Ecto.Changeset.change(source,
              expires_at: DateTime.add(DateTime.utc_now(:second), -1)
            )
          )
      end

      refute Accounts.generate_user_session_token(%{proof | auth_session_id: nil})

      refute Repo.exists?(
               from t in UserToken,
                 where: t.user_id == ^user.id and t.context == "session" and t.id != ^source.id
             )
    end
  end

  test "fresh password authentication cannot mint a session or MFA proof after its password is reset" do
    for factor? <- [false, true] do
      user = user_fixture() |> set_password()
      secret = :crypto.strong_rand_bytes(20)

      user =
        if factor?,
          do:
            Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id))),
          else: user

      authenticated = %{
        user
        | auth_session_id: nil,
          authenticated_at: DateTime.utc_now(:second),
          authenticated_method: "password"
      }

      assert {:ok, {_user, _tokens}} =
               Accounts.update_user_password(user, %{
                 current_password: valid_user_password(),
                 password: "replacement password"
               })

      if factor?,
        do: assert({:error, :invalid_code} = MFA.authenticate(authenticated, MFA.code(secret)))

      assert Repo.get!(User, user.id).totp_last_step == nil

      refute Repo.exists?(
               from t in UserToken, where: t.user_id == ^user.id and t.context == "mfa_proof"
             )

      refute Accounts.generate_user_session_token(authenticated)
    end
  end

  test "an expired MFA proof cannot mint a session while its source remains live" do
    user = user_fixture()
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(user, totp_secret: MFA.encrypt(secret, user.id)))
    source = Repo.get!(UserToken, user.auth_session_id)
    assert {:ok, proof} = MFA.authenticate(user, MFA.code(secret))
    saved = Repo.get_by!(UserToken, user_id: user.id, context: "mfa_proof")

    Repo.update!(
      Ecto.Changeset.change(saved,
        inserted_at: DateTime.add(DateTime.utc_now(:second), -301, :second)
      )
    )

    refute MFA.proof_current?(proof)
    refute Accounts.generate_user_session_token(%{proof | auth_session_id: nil})
    assert Accounts.get_user_by_session_token(source.token)

    assert Repo.aggregate(
             from(t in UserToken, where: t.user_id == ^user.id and t.context == "session"),
             :count
           ) == 1
  end

  test "email plus TOTP never impersonates a password-backed assurance session", %{owner: owner} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))

    user = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        authenticated_method: "magic_link",
        auth_session_id: nil
    }

    assert {:ok, proof} = MFA.authenticate(user, MFA.code(secret))
    token = Accounts.generate_user_session_token(proof)
    {user, _} = Accounts.get_user_by_session_token(token)
    refute Access.assured?(Scope.for_user(user))

    refute Access.allowed?(
             Scope.for_user(%{user | authenticated_method: "password"}),
             :access_manage
           )
  end

  test "factor replacement cannot bypass current factor assurance and lost-factor reset is audited",
       %{owner: owner} do
    secret = :crypto.strong_rand_bytes(20)
    user = Repo.update!(Ecto.Changeset.change(owner, totp_secret: MFA.encrypt(secret, owner.id)))

    plain = %{
      user
      | authenticated_at: DateTime.utc_now(:second),
        auth_session_id: nil,
        mfa_proof: nil
    }

    token = Accounts.generate_user_session_token(plain)
    {plain, _} = Accounts.get_user_by_session_token(token)

    assert {:error, :forbidden} =
             MFA.begin_enrollment(Scope.for_user(plain), valid_user_password())

    assert {:error, :reason_required} = Admission.reset_mfa(user.email, "short")
    assert {:ok, reset} = Admission.reset_mfa(user.email, "Trusted lost device recovery")
    refute reset.totp_secret
    refute Accounts.get_user_by_session_token(token)

    assert Repo.get_by!(Accounts.AccessAudit, action: "mfa.recover", resource_id: user.id).metadata[
             "reason"
           ] == "Trusted lost device recovery"
  end

  test "email and password budgets are finite, hashed and reset only after the window", %{
    owner: owner
  } do
    user = set_password(owner)
    for _ <- 1..10, do: refute(Accounts.get_user_by_email_and_password(user.email, "wrong"))

    refute Accounts.get_user_by_email_and_password(
             String.upcase(user.email),
             valid_user_password()
           )

    assert %{rows: rows} = Repo.query!("SELECT key, attempts FROM account_auth_attempts")
    assert Enum.all?(rows, fn [key, _] -> byte_size(key) == 32 end)

    Repo.query!("UPDATE account_auth_attempts SET expires_at = $1", [
      DateTime.add(DateTime.utc_now(:second), -1)
    ])

    for [key, _] <- rows,
        do: Ixway.RateLimiter.block_until({:auth, key}, System.system_time(:millisecond) - 1)

    assert Accounts.get_user_by_email_and_password(user.email, valid_user_password())
    assert AuthAttempts.allow?(:source, {127, 0, 0, 1})
  end

  test "an administrator's admission does not let a password bypass email verification" do
    user = unconfirmed_user_fixture() |> set_password()
    refute user.confirmed_at
    refute Accounts.get_user_by_email_and_password(user.email, valid_user_password())
  end

  test "deployment recovery scope is explicit and cannot arise from a normal account", %{
    project: p
  } do
    recovery = Access.deployment_operator()
    assert recovery.actor_type == :system and recovery.user == nil
    assert Access.allowed?(recovery, :maintenance_run)
    assert Access.allowed?(recovery, :project_configure, p.id)
    assert Access.current(recovery) == recovery
    refute Access.allowed?(%Scope{role: "deployment_operator"}, :maintenance_run)

    assert {:ok, _} =
             Access.audit(recovery, :recovery_test, p.id, :allowed, %{
               reason: "operator recovery",
               token: "secret"
             })

    audit = Repo.get_by!(Accounts.AccessAudit, action: "recovery_test")
    assert audit.actor_type == "system" and audit.actor_id == nil
    refute Map.has_key?(audit.metadata, "token")
  end

  test "bootstrap is deployment-only and permanently closes after its first successful use", %{
    owner: owner
  } do
    Repo.delete!(owner)
    email = unique_user_email()
    assert {:ok, bootstrapped} = Access.bootstrap_owner(email)
    assert bootstrapped.role == "owner" and bootstrapped.status == "active"
    assert {:error, :bootstrap_closed} = Access.bootstrap_owner(unique_user_email())
    Repo.delete!(bootstrapped)
    assert {:error, :bootstrap_closed} = Access.bootstrap_owner(unique_user_email())
    assert {:error, :reason_required} = Access.recover_owner(email, "short")
    assert {:ok, recovered} = Access.recover_owner(email, "Reviewed owner succession recovery")
    assert recovered.role == "owner"
  end

  test "denied audit attribution preserves a known suspended actor without restoring authority",
       %{scope: scope, owner: owner} do
    Repo.update!(Ecto.Changeset.change(owner, status: "suspended"))
    refute Access.refresh(scope)

    correlation_id = Ecto.UUID.generate()

    assert {:ok, audit} =
             Access.audit(scope, :read_attempt, nil, :denied, %{
               token: "secret",
               correlation_id: correlation_id
             })

    assert audit.actor_id == owner.id and audit.actor_type == "human"
    assert audit.metadata == %{}
    assert audit.correlation_id == correlation_id
    refute Access.allowed?(scope, :query_read)
  end

  defp grant!(user, project, role, extra \\ %{}),
    do:
      Repo.insert!(
        AccessGrant.changeset(
          %AccessGrant{},
          Map.merge(%{user_id: user.id, project_id: project.id, role: role}, extra)
        )
      )
end
