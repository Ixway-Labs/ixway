defmodule Ixway.Gateway.KeyAssociationTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Automation, Commands, Execution}
  alias Ixway.Accounts.{AccessGrant, UserToken}
  alias Ixway.Gateway.{Key, KeyCache, Keys}

  defp name, do: "association-#{System.unique_integer([:positive])}"

  defp project do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Key associations"})
    project
  end

  defp caller(role, project) do
    user = user_fixture(%{role: role, people_read: false, content_read: false})

    if role not in ["owner", "operator"] do
      Repo.insert!(%AccessGrant{user_id: user.id, project_id: project.id, role: role})
    end

    {user, Access.scope(user)}
  end

  test "oversized inference key names fail validation before a database insert" do
    project = project()
    {_person, scope} = caller("member", project)
    oversized = String.duplicate("x", 10_000)
    oversized_grapheme = "x" <> String.duplicate("\u0301", 10_000)

    assert {:error, changeset} =
             Keys.create_key(scope, %{name: oversized, project_id: project.id})

    assert errors_on(changeset).name == ["should be at most 160 character(s)"]

    assert {:error, grapheme_changeset} =
             Keys.create_key(scope, %{name: oversized_grapheme, project_id: project.id})

    assert errors_on(grapheme_changeset).name == ["should be at most 160 character(s)"]
    refute Repo.exists?(from k in Key, where: k.project_id == ^project.id)

    assert {:ok, key, _token} =
             Keys.create_key(scope, %{name: String.duplicate("x", 160), project_id: project.id})

    assert {:error, changeset} =
             Keys.update_key(scope, key.name, %{name: oversized}, key.credential_version)

    assert errors_on(changeset).name == ["should be at most 160 character(s)"]
    assert Repo.get!(Key, key.id).name == key.name
    assert Repo.get!(Key, key.id).credential_version == key.credential_version
  end

  test "administrators can associate a key with an entitled person and members remain self-only" do
    project = project()
    {_admin, admin_scope} = caller("project_admin", project)
    {person, person_scope} = caller("member", project)
    {other, _} = caller("member", project)

    assert {:ok, key, token} =
             Keys.create_key(admin_scope, %{
               name: name(),
               project_id: project.id,
               owner_user_id: person.id
             })

    assert key.owner_user_id == person.id
    assert key.issued_by_user_id == admin_scope.user.id
    assert key.custody_kind == "personal"
    assert {:ok, %{owner_user_id: owner}} = Keys.authenticate(token)
    assert owner == person.id
    assert Enum.any?(Keys.list_keys(person_scope), &(&1.id == key.id))
    refute Enum.any?(Keys.list_keys(Access.scope(other)), &(&1.id == key.id))

    assert {:error, :forbidden} =
             Keys.create_key(person_scope, %{
               name: name(),
               project_id: project.id,
               owner_user_id: other.id
             })

    Repo.update!(change(person, status: "suspended"))
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(token)
  end

  test "person choices exclude ungranted, suspended and expired accounts even without disclosure grants" do
    project = project()
    {_admin, scope} = caller("project_admin", project)
    {person, person_scope} = caller("member", project)
    outsider = user_fixture(%{role: "member"})
    {suspended, _} = caller("member", project)
    {expired, _} = caller("member", project)
    Repo.update!(change(suspended, status: "suspended"))

    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^expired.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    %{people: people} = Keys.association_options(scope, project.id)
    assert {person.id, person.email} in people

    for user <- [outsider, suspended, expired] do
      refute Enum.any?(people, fn {id, _email} -> id == user.id end)

      assert {:error, :forbidden} =
               Keys.create_key(scope, %{
                 name: name(),
                 project_id: project.id,
                 owner_user_id: user.id
               })
    end

    assert Keys.association_options(person_scope, project.id) == %{
             people: [{person.id, person.email}],
             applications: []
           }

    assert Keys.association_options(scope, Ecto.UUID.generate()) == %{
             people: [],
             applications: []
           }
  end

  test "options remain readable after assurance expires while new associations require recent assurance" do
    project = project()
    {admin, scope} = caller("project_admin", project)
    {person, _} = caller("member", project)

    Repo.update_all(from(t in UserToken, where: t.id == ^admin.auth_session_id),
      set: [mfa_verified_at: DateTime.add(DateTime.utc_now(:second), -7201)]
    )

    assert {person.id, person.email} in Keys.association_options(scope, project.id).people

    assert {:error, :forbidden} =
             Keys.create_key(scope, %{
               name: name(),
               project_id: project.id,
               owner_user_id: person.id
             })

    assert {:error, :forbidden} = Keys.create_application(scope, project.id, %{name: name()})
  end

  test "applications can register before telemetry and app keys require same-project human custody" do
    project = project()
    {_admin, scope} = caller("project_admin", project)
    {custodian, member_scope} = caller("member", project)

    assert {:ok, app} = Keys.create_application(scope, project.id, %{name: name()})
    assert app.service_namespace == ""
    assert {app.id, app.name, ""} in Keys.association_options(scope, project.id).applications

    assert {:error, :forbidden} =
             Keys.create_application(member_scope, project.id, %{name: name()})

    assert {:error, changeset} =
             Keys.create_application(scope, project.id, %{name: app.name})

    assert errors_on(changeset).project_id != []

    assert {:ok, key, token} =
             Keys.create_key(scope, %{
               name: name(),
               project_id: project.id,
               custody_kind: "service",
               application_id: app.id,
               service_custodian_user_id: custodian.id
             })

    assert key.application_id == app.id
    assert key.owner_user_id == nil
    assert {:ok, _} = Keys.authenticate(token)

    [listed] = Enum.filter(Keys.list_keys(scope), &(&1.id == key.id))
    assert listed.application.id == app.id
    assert listed.service_custodian_user.email == custodian.email
    assert listed.service_custodian_user.totp_secret == nil
    assert listed.service_custodian_user.hashed_password == nil

    assert {:error, :forbidden} =
             Keys.create_key(member_scope, %{
               name: name(),
               project_id: project.id,
               application_id: app.id
             })

    # A production service key keeps working through its custodian's
    # suspension, flagged for reassignment; a closed custodian stops it.
    Repo.update!(change(custodian, status: "suspended"))
    Keys.refresh_key(key.id)
    assert {:ok, _} = Keys.authenticate(token)
    [listed] = Enum.filter(Keys.list_keys(scope), &(&1.id == key.id))
    assert Keys.custodian_suspended?(listed)

    Repo.update!(change(Repo.reload!(custodian), status: "closed"))
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(token)
  end

  test "application identity cannot cross projects or be replaced after issuance" do
    project = project()
    other_project = project()
    {_admin, scope} = caller("project_admin", project)
    {other_admin, _} = caller("project_admin", other_project)
    {custodian, _} = caller("member", project)
    {:ok, app} = Keys.create_application(scope, project.id, %{name: name()})

    {:ok, other_app} =
      Keys.create_application(Access.scope(other_admin), other_project.id, %{name: name()})

    attrs = %{
      name: name(),
      project_id: project.id,
      custody_kind: "service",
      service_custodian_user_id: custodian.id
    }

    for application_id <- [other_app.id, Ecto.UUID.generate(), "malformed"] do
      assert {:error, :forbidden} =
               Keys.create_key(scope, Map.put(attrs, :application_id, application_id))
    end

    {:ok, key, _token} = Keys.create_key(scope, Map.put(attrs, :application_id, app.id))
    {:ok, replacement} = Keys.create_application(scope, project.id, %{name: name()})

    assert {:error, changeset} =
             Keys.update_key(
               scope,
               key.name,
               %{application_id: replacement.id},
               key.credential_version
             )

    assert errors_on(changeset).application_id == ["cannot change after issuance"]

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE virtual_keys SET application_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(replacement.id), Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end

    assert Repo.get!(Key, key.id).application_id == app.id
  end

  test "SQL cannot insert an application association outside its credential project or custody" do
    project = project()
    other = project()
    {_admin, scope} = caller("project_admin", project)
    {custodian, _} = caller("member", project)
    {:ok, app} = Keys.create_application(scope, project.id, %{name: name()})

    for {project_id, custody_kind, owner_id, custodian_id} <- [
          {other.id, "service", nil, custodian.id},
          {project.id, "personal", custodian.id, nil}
        ] do
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "INSERT INTO virtual_keys (id, name, key_hash, project_id, application_id, custody_kind, owner_user_id, service_custodian_user_id, inserted_at, updated_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, now(), now())",
          [
            Ecto.UUID.dump!(Ecto.UUID.generate()),
            name(),
            :crypto.strong_rand_bytes(32),
            Ecto.UUID.dump!(project_id),
            Ecto.UUID.dump!(app.id),
            custody_kind,
            owner_id && Ecto.UUID.dump!(owner_id),
            custodian_id && Ecto.UUID.dump!(custodian_id)
          ],
          mode: :savepoint
        )
      end
    end
  end

  test "scoped automation can associate app keys but cannot impersonate a person" do
    project = project()
    {_admin, human_scope} = caller("project_admin", project)
    {custodian, _} = caller("member", project)
    {:ok, app} = Keys.create_application(human_scope, project.id, %{name: name()})

    {:ok, _identity, token} =
      Automation.provision(
        name(),
        [:credential_issue, :project_configure],
        [project.id],
        DateTime.add(DateTime.utc_now(:second), 60)
      )

    scope = Automation.authenticate(token)

    assert {:error, :forbidden} =
             Keys.create_key(scope, %{
               name: name(),
               project_id: project.id,
               owner_user_id: custodian.id
             })

    assert {:ok, key, _token} =
             Keys.create_key(scope, %{
               name: name(),
               project_id: project.id,
               custody_kind: "service",
               application_id: app.id,
               service_custodian_user_id: custodian.id
             })

    assert key.issued_by_user_id == nil
    assert Keys.association_options(scope, project.id) == %{people: [], applications: []}
  end

  test "rotation invalidates the old token and stale projections without changing ownership or expiry" do
    project = project()
    {person, scope} = caller("member", project)
    {:ok, key, old_token} = Keys.create_key(scope, %{name: name(), project_id: project.id})
    ticket = KeyCache.snapshot_ticket()
    {[{old_projection, true}], started} = Keys.load_projection([key.id])

    assert {:ok, rotated, new_token} = Keys.rotate_key(scope, key.name, key.credential_version)
    refute old_token == new_token
    assert rotated.id == key.id
    assert rotated.owner_user_id == person.id
    assert rotated.expires_at == key.expires_at
    assert rotated.credential_version == key.credential_version + 1
    assert :error = Keys.authenticate(old_token)
    assert {:ok, %{id: id}} = Keys.authenticate(new_token)
    assert id == key.id

    assert {:error, :stale_projection} =
             KeyCache.put_projection(ticket, old_projection, true, started)

    assert :error = Keys.authenticate(old_token)
    assert {:error, :stale_version} = Keys.rotate_key(scope, key.name, key.credential_version)
    assert {:error, :stale_version} = Keys.revoke_key(scope, key.name, key.credential_version)
    assert {:ok, _} = Keys.revoke_key(scope, key.name, rotated.credential_version)
    assert :error = Keys.authenticate(new_token)
    assert {:error, :forbidden} = Keys.rotate_key(scope, key.name, rotated.credential_version + 1)
  end

  test "human administrators explicitly mint nonexpiring keys without weakening project limits" do
    project = project()

    for role <- ["owner", "operator", "project_admin"] do
      {_admin, scope} = caller(role, project)

      assert {:ok, key, token} =
               Keys.create_key(scope, %{
                 name: name(),
                 project_id: project.id,
                 expires_at: nil
               })

      assert key.expires_at == nil
      assert Repo.get!(Key, key.id).expires_at == nil

      assert {:ok, %{expires_at: nil, rpm_limit: 60, tpm_limit: 100_000}} =
               Keys.authenticate(token)
    end

    {_admin, scope} = caller("project_admin", project)

    {:ok, key, token} =
      Keys.create_key(scope, %{name: name(), project_id: project.id, expires_at: nil})

    old = DateTime.add(DateTime.utc_now(:second), -31, :day)
    Repo.update_all(from(k in Key, where: k.id == ^key.id), set: [inserted_at: old])
    {:ok, project} = Execution.update_project(project.id, %{credential_rpm_limit: 5})
    Keys.refresh_key(key.id)

    assert {:ok, %{expires_at: nil, authority_valid_until: nil, rpm_limit: 5}} =
             Keys.authenticate(token)

    assert {:ok, rotated, replacement} =
             Keys.rotate_key(scope, key.name, key.credential_version + 1)

    assert rotated.expires_at == nil
    assert :error = Keys.authenticate(token)
    assert {:ok, %{expires_at: nil, rpm_limit: 5}} = Keys.authenticate(replacement)
    {:ok, _} = Execution.update_project(project.id, %{status: "disabled"})
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(replacement)
  end

  test "nonexpiring person keys remain editable by their owner and lose authority with their grant" do
    project = project()
    {_admin, admin_scope} = caller("project_admin", project)
    {person, scope} = caller("member", project)

    {:ok, key, token} =
      Keys.create_key(admin_scope, %{
        name: name(),
        project_id: project.id,
        owner_user_id: person.id,
        expires_at: nil
      })

    assert {:ok, updated} =
             Keys.update_key(scope, key.name, %{rpm_limit: 5}, key.credential_version)

    assert updated.expires_at == nil

    assert {:ok, rotated, replacement} =
             Keys.rotate_key(scope, key.name, updated.credential_version)

    assert rotated.expires_at == nil
    assert :error = Keys.authenticate(token)
    assert {:ok, %{expires_at: nil}} = Keys.authenticate(replacement)
    ticket = KeyCache.snapshot_ticket()
    {[{projection, true}], started} = Keys.load_projection([key.id])
    Repo.delete_all(from(g in AccessGrant, where: g.user_id == ^person.id))
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(replacement)

    assert {:error, :stale_projection} =
             KeyCache.put_projection(ticket, projection, true, started)

    assert :error = Keys.authenticate(replacement)
  end

  test "an old nonexpiring key can be narrowed to a dated lifetime without changing history" do
    project = project()
    {_admin, admin_scope} = caller("project_admin", project)
    {person, member_scope} = caller("member", project)

    {:ok, key, token} =
      Keys.create_key(admin_scope, %{
        name: name(),
        project_id: project.id,
        owner_user_id: person.id,
        expires_at: nil
      })

    original_creation = DateTime.add(DateTime.utc_now(:second), -31, :day)
    Repo.update_all(from(k in Key, where: k.id == ^key.id), set: [inserted_at: original_creation])
    key = Repo.get!(Key, key.id)
    expiry = DateTime.add(DateTime.utc_now(:second), 2, :day)

    assert {:ok, dated} =
             Keys.update_key(
               member_scope,
               key.name,
               %{expires_at: expiry},
               key.credential_version
             )

    assert dated.inserted_at == original_creation
    assert dated.expires_at == expiry
    assert DateTime.diff(dated.expiry_policy_started_at, DateTime.utc_now(), :second) in -2..0
    assert {:ok, %{expires_at: ^expiry}} = Keys.authenticate(token)

    assert {:ok, edited} =
             Keys.update_key(
               member_scope,
               key.name,
               %{rpm_limit: 5, expiry_policy_started_at: DateTime.add(expiry, 365, :day)},
               dated.credential_version
             )

    assert edited.expiry_policy_started_at == dated.expiry_policy_started_at
    assert edited.inserted_at == original_creation

    assert {:ok, rotated, replacement} =
             Keys.rotate_key(member_scope, key.name, edited.credential_version)

    assert rotated.expiry_policy_started_at == dated.expiry_policy_started_at
    assert rotated.expires_at == expiry
    assert :error = Keys.authenticate(token)
    {:ok, _} = Execution.update_project(project.id, %{credential_max_days: 1})
    Keys.refresh_key(key.id)
    capped = DateTime.add(dated.expiry_policy_started_at, 1, :day)
    assert {:ok, %{expires_at: ^capped, rpm_limit: 5}} = Keys.authenticate(replacement)
    assert Repo.get!(Key, key.id).expires_at == expiry
    Repo.update!(change(person, status: "suspended"))
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(replacement)
  end

  test "returning to a dated lifetime uses the current ceiling while finite edits never reset it" do
    project = project()
    {_admin, admin_scope} = caller("project_admin", project)
    {person, member_scope} = caller("member", project)
    {:ok, project} = Execution.update_project(project.id, %{credential_max_days: 2})

    {:ok, key, _} =
      Keys.create_key(admin_scope, %{
        name: name(),
        project_id: project.id,
        owner_user_id: person.id,
        expires_at: nil
      })

    Repo.update_all(from(k in Key, where: k.id == ^key.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -3, :day)]
    )

    key = Repo.get!(Key, key.id)
    too_late = DateTime.add(DateTime.utc_now(:second), 3, :day)

    assert {:error, {:credential_policy_exceeded, [%{field: :expires_at}]}} =
             Keys.update_key(
               member_scope,
               key.name,
               %{expires_at: too_late},
               key.credential_version
             )

    assert Repo.get!(Key, key.id).expiry_policy_started_at == nil
    expiry = DateTime.add(DateTime.utc_now(:second), 1, :day)

    assert {:ok, dated} =
             Keys.update_key(
               member_scope,
               key.name,
               %{expires_at: expiry},
               key.credential_version
             )

    assert {:error, :forbidden} =
             Keys.update_key(
               member_scope,
               key.name,
               %{expires_at: DateTime.add(expiry, 1)},
               dated.credential_version
             )

    assert {:error, :forbidden} =
             Keys.update_key(member_scope, key.name, %{expires_at: nil}, dated.credential_version)

    assert {:ok, timeless} =
             Keys.update_key(admin_scope, key.name, %{expires_at: nil}, dated.credential_version)

    assert timeless.expiry_policy_started_at == dated.expiry_policy_started_at

    assert {:ok, rotated, _} =
             Keys.rotate_key(member_scope, key.name, timeless.credential_version)

    assert rotated.expires_at == nil
    assert rotated.expiry_policy_started_at == dated.expiry_policy_started_at

    assert {:ok, narrowed} =
             Keys.update_key(
               member_scope,
               key.name,
               %{expires_at: expiry},
               rotated.credential_version
             )

    assert DateTime.compare(narrowed.expiry_policy_started_at, dated.expiry_policy_started_at) !=
             :lt

    assert narrowed.inserted_at == key.inserted_at

    {:ok, finite, _} =
      Keys.create_key(member_scope, %{name: name(), project_id: project.id})

    assert finite.expiry_policy_started_at == nil

    assert {:ok, ordinary_edit} =
             Keys.update_key(
               member_scope,
               finite.name,
               %{rpm_limit: 5, expiry_policy_started_at: DateTime.add(expiry, 365, :day)},
               finite.credential_version
             )

    assert ordinary_edit.expiry_policy_started_at == nil

    Repo.update_all(from(k in Key, where: k.id == ^finite.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -3, :day)]
    )

    stale = Repo.get!(Key, finite.id)

    assert {:error, {:credential_policy_exceeded, [%{field: :expires_at}]}} =
             Keys.update_key(
               admin_scope,
               finite.name,
               %{expires_at: expiry, expiry_policy_started_at: DateTime.utc_now(:second)},
               stale.credential_version
             )

    assert Repo.get!(Key, finite.id).expiry_policy_started_at == nil
  end

  test "the database rejects future expiry policy clocks and resetting a dated key's clock" do
    project = project()
    {_admin, scope} = caller("project_admin", project)

    {:ok, key, _} =
      Keys.create_key(scope, %{name: name(), project_id: project.id, expires_at: nil})

    future = DateTime.add(DateTime.utc_now(:second), 365, :day)

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE virtual_keys SET expires_at = $1, expiry_policy_started_at = $1 WHERE id = $2",
        [DateTime.to_naive(future), Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end

    assert Repo.get!(Key, key.id).expiry_policy_started_at == nil

    {:ok, dated} =
      Keys.update_key(
        scope,
        key.name,
        %{expires_at: DateTime.add(DateTime.utc_now(:second), 1, :day)},
        key.credential_version
      )

    for proposed <- [nil, DateTime.to_naive(future)] do
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE virtual_keys SET expiry_policy_started_at = $1 WHERE id = $2",
          [proposed, Ecto.UUID.dump!(key.id)],
          mode: :savepoint
        )
      end
    end

    assert Repo.get!(Key, key.id).expiry_policy_started_at == dated.expiry_policy_started_at
  end

  test "members and machine callers cannot remove dated expiry or mint an unbounded lifetime" do
    project = project()
    {person, member_scope} = caller("member", project)
    {_admin, admin_scope} = caller("project_admin", project)
    {:ok, app} = Keys.create_application(admin_scope, project.id, %{name: name()})

    assert {:error, :forbidden} =
             Keys.create_key(member_scope, %{
               name: name(),
               project_id: project.id,
               expires_at: nil
             })

    {:ok, key, _} =
      Keys.create_key(member_scope, %{name: name(), project_id: project.id})

    assert {:error, :forbidden} =
             Keys.update_key(member_scope, key.name, %{expires_at: nil}, key.credential_version)

    {:ok, _identity, machine_token} =
      Automation.provision(
        name(),
        [:credential_issue, :project_configure],
        [project.id],
        DateTime.add(DateTime.utc_now(:second), 60)
      )

    machine_scope = Automation.authenticate(machine_token)

    app_attrs = %{
      name: name(),
      project_id: project.id,
      custody_kind: "service",
      application_id: app.id,
      service_custodian_user_id: person.id
    }

    assert {:error, :forbidden} =
             Keys.create_key(machine_scope, Map.put(app_attrs, :expires_at, nil))

    {:ok, app_key, _} = Keys.create_key(machine_scope, app_attrs)

    assert {:error, :forbidden} =
             Keys.update_key(
               machine_scope,
               app_key.name,
               %{expires_at: nil},
               app_key.credential_version
             )

    assert {:ok, updated} =
             Keys.update_key(admin_scope, key.name, %{expires_at: nil}, key.credential_version)

    assert updated.expires_at == nil
  end

  test "nonexpiring application keys still expire with their human custodian's entitlement" do
    project = project()
    {_admin, scope} = caller("project_admin", project)
    {custodian, _member_scope} = caller("member", project)
    {:ok, app} = Keys.create_application(scope, project.id, %{name: name()})
    deadline = DateTime.add(DateTime.utc_now(:second), 60)

    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^custodian.id),
      set: [expires_at: deadline]
    )

    {:ok, key, token} =
      Keys.create_key(scope, %{
        name: name(),
        project_id: project.id,
        custody_kind: "service",
        application_id: app.id,
        service_custodian_user_id: custodian.id,
        expires_at: nil
      })

    assert {:ok, %{expires_at: nil, authority_valid_until: ^deadline}} =
             Keys.authenticate(token)

    Repo.update_all(from(g in AccessGrant, where: g.user_id == ^custodian.id),
      set: [expires_at: DateTime.add(DateTime.utc_now(:second), -1)]
    )

    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(token)
    assert {:error, :forbidden} = Keys.rotate_key(scope, key.name, key.credential_version)
  end

  test "another member cannot rotate or revoke an owned key and revoked sessions lose mutation authority" do
    project = project()
    {person, scope} = caller("member", project)
    {_outsider, other_scope} = caller("member", project)
    {:ok, key, token} = Keys.create_key(scope, %{name: name(), project_id: project.id})
    assert {:error, :not_found} = Keys.rotate_key(other_scope, key.name, key.credential_version)
    assert {:error, :not_found} = Keys.revoke_key(other_scope, key.name, key.credential_version)
    Repo.delete_all(from t in UserToken, where: t.id == ^person.auth_session_id)
    assert {:error, :not_found} = Keys.rotate_key(scope, key.name, key.credential_version)
    assert {:ok, _} = Keys.authenticate(token)
  end

  test "administration cannot rotate a credential whose person or custodian has lost entitlement" do
    project = project()
    {_admin, admin_scope} = caller("project_admin", project)
    {person, _} = caller("member", project)

    {:ok, personal, _} =
      Keys.create_key(admin_scope, %{
        name: name(),
        project_id: project.id,
        owner_user_id: person.id
      })

    {:ok, service, _} =
      Keys.create_key(admin_scope, %{
        name: name(),
        project_id: project.id,
        custody_kind: "service",
        service_custodian_user_id: person.id
      })

    Repo.update!(change(person, status: "suspended"))

    for key <- [personal, service] do
      assert {:error, :forbidden} =
               Keys.rotate_key(admin_scope, key.name, key.credential_version)

      assert Repo.get!(Key, key.id).credential_version == key.credential_version
      assert {:ok, _} = Keys.revoke_key(admin_scope, key.name, key.credential_version)
    end
  end

  test "rolled-back rotation keeps the original token valid and never publishes the replacement" do
    project = project()
    {_person, scope} = caller("member", project)
    {:ok, key, old_token} = Keys.create_key(scope, %{name: name(), project_id: project.id})

    assert {:error, :cancelled} =
             Commands.run(
               scope,
               &Access.allowed?(&1, :credential_issue, project.id),
               fn ->
                 {:ok, _rotated, token} = Keys.rotate_key(scope, key.name, key.credential_version)
                 send(self(), {:uncommitted_token, token})
                 assert {:ok, _} = Keys.authenticate(old_token)
                 assert :error = Keys.authenticate(token)
                 Repo.rollback(:cancelled)
               end,
               fn -> {:error, :cancelled} end
             )

    assert_receive {:uncommitted_token, token}
    assert Repo.get!(Key, key.id).credential_version == key.credential_version
    assert {:ok, _} = Keys.authenticate(old_token)
    assert :error = Keys.authenticate(token)
  end
end
