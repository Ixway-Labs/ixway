defmodule Ixway.Gateway.CredentialAuthorityTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.{Access, Automation, Commands, Execution}
  alias Ixway.Accounts.{AccessAudit, AccessGrant}
  alias Ixway.Gateway.{KeyCache, Keys}

  defp name, do: "authority-#{System.unique_integer([:positive])}"

  # An access change invalidates at once and re-projects off the request
  # path; project the keys now so the assertion reads the settled snapshot.
  defp project_now!(keys) do
    :sys.get_state(KeyCache)
    Enum.each(keys, &Keys.refresh_key(&1.id))
  end

  defp caller(role \\ "member", project_id \\ Execution.Project.default_id()) do
    user = user_fixture(%{role: role})

    if role not in ["owner", "operator"] do
      Repo.insert!(%AccessGrant{user_id: user.id, project_id: project_id, role: role})
    end

    {user, Access.scope(user)}
  end

  test "personal issuance follows current membership and freezes server-owned identity" do
    {user, scope} = caller()
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Other"})
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), project_id: project.id})

    assert {:error, :forbidden} =
             Keys.create_key(scope, %{name: name(), owner_user_id: Ecto.UUID.generate()})

    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), role: "ask"})

    assert {:ok, key, token} = Keys.create_key(scope, %{name: name(), rpm_limit: 20})
    assert key.owner_user_id == user.id
    assert key.custody_kind == "personal"
    assert {:ok, %{id: id}} = Keys.authenticate(token)
    assert id == key.id

    assert {:error, changeset} =
             Keys.update_key(scope, key.name, %{project_id: project.id}, key.credential_version)

    assert errors_on(changeset).project_id == ["cannot change after issuance"]

    assert {:error, :forbidden} =
             Keys.update_key(scope, key.name, %{rpm_limit: 21}, key.credential_version)

    assert {:error, :forbidden} =
             Keys.update_key(scope, key.name, %{rpm_limit: nil}, key.credential_version)

    assert {:ok, _} = Keys.update_key(scope, key.name, %{rpm_limit: 10}, key.credential_version)
  end

  test "only gateway authority flags a key to switch routing policy" do
    {_member, member} = caller()
    assert {:error, :forbidden} = Keys.create_key(member, %{name: name(), policy_override: true})
    assert {:ok, ordinary, ordinary_token} = Keys.create_key(member, %{name: name()})
    refute ordinary.policy_override
    assert {:ok, %{policy_override: false}} = Keys.authenticate(ordinary_token)

    assert {:error, :forbidden} =
             Keys.update_key(member, ordinary.name, %{policy_override: true}, :current)

    {_owner, owner} = caller("owner")
    assert {:ok, flagged, token} = Keys.create_key(owner, %{name: name(), policy_override: true})
    assert flagged.policy_override
    assert {:ok, %{policy_override: true}} = Keys.authenticate(token)

    assert {:ok, %{policy_override: false}} =
             Keys.update_key(owner, flagged.name, %{policy_override: false}, :current)

    assert {:ok, %{policy_override: false}} = Keys.authenticate(token)
  end

  test "the current revision skips only the version check" do
    {_member, member} = caller()
    {_other, other} = caller()
    assert {:ok, key, _token} = Keys.create_key(member, %{name: name(), rpm_limit: 10})

    assert {:ok, updated} = Keys.update_key(member, key.name, %{rpm_limit: 9}, :current)
    assert updated.credential_version > key.credential_version

    # The version the caller first read is stale now, and an absent one never matches.
    for version <- [key.credential_version, to_string(key.credential_version), "current", nil] do
      assert {:error, :stale_version} =
               Keys.update_key(member, key.name, %{rpm_limit: 8}, version)
    end

    assert {:error, _} = Keys.update_key(other, key.name, %{rpm_limit: 8}, :current)
    assert {:error, :forbidden} = Keys.update_key(member, key.name, %{rpm_limit: 11}, :current)
    assert Repo.reload!(updated).rpm_limit == 9

    for change <- [&Keys.rotate_key/3, &Keys.revoke_key/3] do
      for version <- [key.credential_version, "current", nil] do
        assert {:error, :stale_version} = change.(member, key.name, version)
      end

      assert {:error, _} = change.(other, key.name, :current)
    end

    assert {:ok, rotated, _token} = Keys.rotate_key(member, key.name, :current)
    assert rotated.credential_version > updated.credential_version
    assert {:ok, %{status: "revoked"}} = Keys.revoke_key(member, key.name, :current)
  end

  test "grant removal denies credentials and a stale snapshot cannot restore them" do
    {user, scope} = caller()
    {:ok, key, token} = Keys.create_key(scope, %{name: name()})
    ticket = KeyCache.snapshot_ticket()
    {rows, started} = Keys.load_projection()
    Repo.delete_all(from g in AccessGrant, where: g.user_id == ^user.id)
    send(KeyCache, {:access_changed, user.id, 2})
    :sys.get_state(KeyCache)
    assert Keys.authenticate(token) == :error
    assert :ok = KeyCache.install_snapshot(ticket, rows, started)
    assert Keys.authenticate(token) == :error
    assert Enum.any?(rows, fn {row, _} -> row.id == key.id end)
  end

  test "expired local authority is unavailable and failed reconciliation does not renew it" do
    {:ok, key, token} = Keys.create_key_system(%{name: name()})
    expired = System.monotonic_time(:millisecond) - KeyCache.lease_ms() - 1
    assert :ok = KeyCache.put_projection(key, true, expired)
    assert Keys.authenticate(token) == {:error, :authority_unavailable}

    ticket = KeyCache.snapshot_ticket()

    assert {:error, :authority_unavailable} =
             KeyCache.install_snapshot(ticket, [{key, true}], expired)

    assert Keys.authenticate(token) == {:error, :authority_unavailable}
    ref = make_ref()

    {:noreply, state} =
      KeyCache.handle_info(
        {:DOWN, ref, :process, self(), :database_unavailable},
        %{sweep_ref: ref, sweep_timer: nil}
      )

    Process.cancel_timer(state.sweep_timer)
    assert Keys.authenticate(token) == {:error, :authority_unavailable}
    assert {:ok, _} = Keys.revoke_key_system(key.name)
    assert Keys.authenticate(token) == :error
  end

  test "an older complete snapshot cannot overwrite newer authority" do
    {:ok, key, token} = Keys.create_key_system(%{name: name()})
    old_ticket = KeyCache.snapshot_ticket()
    new_ticket = KeyCache.snapshot_ticket()
    now = System.monotonic_time(:millisecond)
    assert :ok = KeyCache.install_snapshot(new_ticket, [{key, false}], now)

    assert {:error, :authority_unavailable} =
             KeyCache.install_snapshot(old_ticket, [{key, true}], now)

    assert Keys.authenticate(token) == :error
  end

  test "an older targeted projection cannot overwrite a newer complete denial or restore an internal role" do
    {user, scope} = caller("operator")
    {:ok, key, token} = Keys.create_key(scope, %{name: name(), role: "ask"})
    assert {:ok, _} = Keys.key_for_role("ask")

    old_ticket = KeyCache.snapshot_ticket()
    {[{old_key, true}], old_started} = Keys.load_projection([key.id])

    # Deliberately omit the change notification: a periodic authoritative
    # snapshot must fence a delayed targeted read even after missed PubSub.
    Repo.update!(change(user, status: "suspended"))
    new_ticket = KeyCache.snapshot_ticket()
    {rows, new_started} = Keys.load_projection()
    assert :ok = KeyCache.install_snapshot(new_ticket, rows, new_started)
    assert :error = Keys.authenticate(token)
    assert :error = Keys.key_for_role("ask")

    assert {:error, :stale_projection} =
             KeyCache.put_projection(old_ticket, old_key, true, old_started)

    assert :error = Keys.authenticate(token)
    assert :error = Keys.key_for_role("ask")
  end

  test "a delayed targeted projection cannot widen a newer complete project policy" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Refresh ordering"})
    {_user, scope} = caller("member", project.id)
    {:ok, key, token} = Keys.create_key(scope, %{name: name(), project_id: project.id})
    old_ticket = KeyCache.snapshot_ticket()
    {[{old_key, true}], old_started} = Keys.load_projection([key.id])
    assert old_key.rpm_limit == 60

    Repo.update!(change(project, credential_rpm_limit: 5))
    new_ticket = KeyCache.snapshot_ticket()
    {rows, new_started} = Keys.load_projection()
    assert :ok = KeyCache.install_snapshot(new_ticket, rows, new_started)
    assert {:ok, %{rpm_limit: 5}} = Keys.authenticate(token)

    assert {:error, :stale_projection} =
             KeyCache.put_projection(old_ticket, old_key, true, old_started)

    assert {:ok, %{rpm_limit: 5}} = Keys.authenticate(token)
  end

  test "project suspension reaches inference and telemetry admission" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Suspension"})
    {:ok, _key, token} = Keys.create_key_system(%{name: name(), project_id: project.id})
    {:ok, _credential, telemetry} = Execution.create_credential(project.id, %{name: name()})
    assert {:ok, _, _} = Execution.authenticate(telemetry, "traces")
    assert {:ok, _} = Keys.authenticate(token)

    assert {:ok, _} = Execution.update_project(project.id, %{status: "disabled"})
    assert Keys.authenticate(token) == :error
    assert Execution.authenticate(telemetry, "traces") == :error
  end

  test "service ownership survives its creator while custody must remain authorized" do
    {creator, scope} = caller("operator")
    {custodian, _scope} = caller()

    {:ok, key, token} =
      Keys.create_key(scope, %{
        name: name(),
        custody_kind: "service",
        service_custodian_user_id: custodian.id
      })

    assert key.owner_user_id == nil
    Repo.update!(change(creator, status: "suspended"))
    Keys.refresh_key(key.id)
    assert {:ok, _} = Keys.authenticate(token)

    # Suspension leaves a service key working; closing the custodian stops it.
    Repo.update!(change(custodian, status: "suspended"))
    send(KeyCache, {:access_changed, custodian.id, 2})
    project_now!([key])
    assert {:ok, _} = Keys.authenticate(token)

    Repo.update!(change(Repo.reload!(custodian), status: "closed"))
    send(KeyCache, {:access_changed, custodian.id, 3})
    :sys.get_state(KeyCache)
    assert Keys.authenticate(token) == :error
  end

  test "suspension withholds a person's own credentials and reactivation restores them" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Suspension"})
    {owner, owner_scope} = caller("owner")
    {user, scope} = caller("member", project.id)

    {:ok, personal, personal_token} =
      Keys.create_key(scope, %{name: name(), project_id: project.id})

    {:ok, service, service_token} =
      Keys.create_key(owner_scope, %{
        name: name(),
        project_id: project.id,
        custody_kind: "service",
        service_custodian_user_id: user.id
      })

    {:ok, _credential, telemetry} =
      Execution.create_credential(scope, project.id, %{name: name()})

    assert {:ok, _} = Keys.authenticate(personal_token)
    assert {:ok, _, _} = Execution.authenticate(telemetry, "traces")

    assert {:ok, suspended} =
             Access.update_user(owner_scope, user.id, %{status: "suspended"}, user.access_version)

    project_now!([personal, service])
    assert :error = Keys.authenticate(personal_token)
    assert :error = Execution.authenticate(telemetry, "traces")
    assert {:ok, _} = Keys.authenticate(service_token)
    # Nothing is revoked.
    assert Repo.reload!(personal).status == "active"
    assert Repo.reload!(service).status == "active"

    assert {:ok, _} =
             Access.update_user(
               owner_scope,
               user.id,
               %{status: "active"},
               suspended.access_version
             )

    project_now!([personal, service])
    assert {:ok, _} = Keys.authenticate(personal_token)
    assert {:ok, _, _} = Execution.authenticate(telemetry, "traces")
    assert owner.id != user.id
  end

  test "closing a custodian's account fences its service key; suspension does not" do
    {_owner, owner_scope} = caller("owner")
    {custodian, _scope} = caller()

    {:ok, service, token} =
      Keys.create_key(owner_scope, %{
        name: name(),
        custody_kind: "service",
        service_custodian_user_id: custodian.id
      })

    assert {:ok, suspended} =
             Access.update_user(
               owner_scope,
               custodian.id,
               %{status: "suspended"},
               custodian.access_version
             )

    project_now!([service])
    assert {:ok, _} = Keys.authenticate(token)

    assert {:ok, _closed} =
             Access.update_user(
               owner_scope,
               custodian.id,
               %{status: "closed"},
               suspended.access_version
             )

    project_now!([service])
    assert :error = Keys.authenticate(token)
  end

  test "grant expiry caps a lease earlier than the ordinary freshness horizon" do
    {user, scope} = caller()
    past = DateTime.add(DateTime.utc_now(:second), -1)
    {:ok, key, token} = Keys.create_key(scope, %{name: name()})
    expired_key = %{key | authority_valid_until: past}
    KeyCache.put_projection(expired_key, true, System.monotonic_time(:millisecond))
    assert Keys.authenticate(token) == :error
    assert user.id == key.owner_user_id
  end

  test "a targeted refresh started before suspension cannot restore entitlement" do
    {user, scope} = caller()
    {:ok, key, token} = Keys.create_key(scope, %{name: name()})
    ticket = KeyCache.snapshot_ticket()
    {[{projected, true}], started} = Keys.load_projection([key.id])
    Repo.update!(change(user, status: "suspended"))
    send(KeyCache, {:access_changed, user.id, 2})
    :sys.get_state(KeyCache)
    assert :error == Keys.authenticate(token)

    assert {:error, :stale_projection} ==
             KeyCache.put_projection(ticket, projected, true, started)

    assert :error == Keys.authenticate(token)
  end

  test "project administrators cannot mint internal roles, forge system custody, or elevate an existing key" do
    {_user, scope} = caller("project_admin")
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), role: "ask"})
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), custody_kind: "system"})
    {:ok, key, _} = Keys.create_key(scope, %{name: name()})

    assert {:error, :forbidden} =
             Keys.update_key(scope, key.name, %{role: "extraction"}, key.credential_version)

    assert {:error, changeset} =
             Keys.update_key(
               scope,
               key.name,
               %{custody_kind: "system", owner_user_id: nil},
               key.credential_version
             )

    assert errors_on(changeset).custody_kind == ["cannot change after issuance"]
  end

  test "external credentials inherit finite project ceilings and cannot exceed them" do
    {:ok, project} =
      Execution.create_project(%{
        slug: name(),
        name: "Policy",
        credential_max_days: 2,
        credential_rpm_limit: 10,
        credential_tpm_limit: 500,
        credential_budget_usd: "5.00",
        credential_budget_window: "daily",
        credential_allowed_intents: []
      })

    {user, scope} = caller("member", project.id)
    assert {:ok, key, token} = Keys.create_key(scope, %{name: name(), project_id: project.id})
    assert key.rpm_limit == 10 and key.tpm_limit == 500
    assert Decimal.equal?(key.budget_usd, Decimal.new("5.00"))
    assert key.budget_window == "daily" and key.allowed_intents == []
    assert key.issued_by_user_id == user.id
    assert DateTime.diff(key.expires_at, DateTime.utc_now(), :second) in 172_790..172_800
    assert {:ok, _} = Keys.authenticate(token)

    for {attrs, field, ceiling} <- [
          {%{rpm_limit: 11}, :rpm_limit, 10},
          {%{tpm_limit: 501}, :tpm_limit, 500},
          {%{budget_usd: "5.01", budget_window: "daily"}, :budget_usd, Decimal.new("5.00")},
          {%{budget_usd: "1.00", budget_window: "monthly"}, :budget_window, "daily"},
          {%{expires_at: DateTime.add(DateTime.utc_now(:second), 3, :day)}, :expires_at, nil}
        ] do
      assert {:error, {:credential_policy_exceeded, [violation]}} =
               Keys.create_key(scope, Map.merge(%{name: name(), project_id: project.id}, attrs))

      assert violation.field == field and violation.problem == :exceeds
      if ceiling, do: assert(violation.ceiling == ceiling)
    end

    assert {:error, {:credential_policy_exceeded, violations}} =
             Keys.create_key(scope, %{
               name: name(),
               project_id: project.id,
               rpm_limit: "1000",
               tpm_limit: 10_000_000
             })

    assert [
             %{field: :rpm_limit, requested: "1000", ceiling: 10},
             %{field: :tpm_limit, requested: 10_000_000, ceiling: 500}
           ] = violations

    assert {:ok, credential, telemetry} =
             Execution.create_credential(scope, project.id, %{name: name()})

    assert credential.owner_user_id == user.id and credential.expires_at != nil
    assert {:ok, _, _} = Execution.authenticate(telemetry, "traces")

    assert {:error, {:credential_policy_exceeded, [%{field: :expires_at}]}} =
             Execution.create_credential(scope, project.id, %{
               name: name(),
               expires_at: DateTime.add(DateTime.utc_now(:second), 3, :day)
             })
  end

  test "project policy tightening narrows cached authority after reconciliation" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Policy"})
    {_user, scope} = caller("member", project.id)
    {:ok, key, token} = Keys.create_key(scope, %{name: name(), project_id: project.id})
    assert {:ok, %{rpm_limit: 60}} = Keys.authenticate(token)

    {:ok, _} =
      Execution.update_project(project.id, %{
        credential_rpm_limit: 5,
        credential_allowed_intents: []
      })

    Keys.refresh_key(key.id)
    assert {:ok, %{rpm_limit: 5, allowed_intents: []}} = Keys.authenticate(token)
  end

  test "omitted and blank inference expiry still inherit a finite lifetime and telemetry stays bounded" do
    {:ok, project} =
      Execution.create_project(%{slug: name(), name: "Expiry choice", credential_max_days: 2})

    for role <- ["member", "project_admin"] do
      {_user, scope} = caller(role, project.id)

      for attrs <- [%{}, %{expires_at: ""}] do
        assert {:ok, key, _token} =
                 Keys.create_key(scope, Map.merge(%{name: name(), project_id: project.id}, attrs))

        assert DateTime.diff(key.expires_at, DateTime.utc_now(), :second) in 172_790..172_800
      end

      for {expiry, problem} <- [
            {"invalid", :invalid},
            {DateTime.add(DateTime.utc_now(:second), -1), :past},
            {DateTime.add(DateTime.utc_now(:second), 3, :day), :exceeds}
          ] do
        assert {:error, {:credential_policy_exceeded, [%{field: :expires_at, problem: ^problem}]}} =
                 Keys.create_key(scope, %{
                   name: name(),
                   project_id: project.id,
                   expires_at: expiry
                 })
      end

      assert {:ok, credential, telemetry} =
               Execution.create_credential(scope, project.id, %{name: name(), expires_at: nil})

      assert DateTime.diff(credential.expires_at, DateTime.utc_now(), :second) in 172_790..172_800
      assert {:ok, _, _} = Execution.authenticate(telemetry, "traces")

      Repo.update!(
        change(credential,
          expires_at: nil,
          inserted_at: DateTime.add(DateTime.utc_now(), -3, :day)
        )
      )

      assert :error = Execution.authenticate(telemetry, "traces")
    end
  end

  test "known credential expiry denies inference and telemetry rather than retrying authority" do
    {user, scope} = caller()
    {:ok, key, token} = Keys.create_key(scope, %{name: name()})

    {:ok, credential, telemetry} =
      Execution.create_credential(scope, key.project_id, %{name: name()})

    past = DateTime.add(DateTime.utc_now(:second), -1)
    Repo.update!(change(key, expires_at: past))
    Repo.update!(change(credential, expires_at: past))
    Keys.refresh_key(key.id)
    assert Keys.authenticate(token) == :error
    assert Execution.authenticate(telemetry, "traces") == :error
    assert key.owner_user_id == user.id
  end

  test "revocation is permanent at changeset and database boundaries" do
    {:ok, key, _} = Keys.create_key_system(%{name: name()})
    {:ok, _} = Keys.revoke_key_system(key.name)
    assert {:error, changeset} = Keys.update_key_system(key.name, %{status: "active"})
    assert errors_on(changeset).status == ["cannot reactivate a revoked credential"]

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE virtual_keys SET status = 'active' WHERE id = $1",
        [Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end
  end

  test "a stale credential edit cannot overwrite a newer budget or routing policy" do
    {_user, scope} = caller()
    {:ok, key, _} = Keys.create_key(scope, %{name: name(), rpm_limit: 20})
    assert {:error, :stale_version} = Keys.update_key(scope, key.name, %{rpm_limit: 10})

    assert {:ok, updated} =
             Keys.update_key(scope, key.name, %{
               rpm_limit: 10,
               expected_version: key.credential_version
             })

    assert updated.credential_version == key.credential_version + 1

    assert {:error, :stale_version} =
             Keys.update_key(scope, key.name, %{rpm_limit: 15}, key.credential_version)

    assert Repo.get!(Ixway.Gateway.Key, key.id).rpm_limit == 10
  end

  test "project administrators can tighten policy without granting themselves a larger issuance ceiling" do
    {:ok, project} =
      Execution.create_project(%{
        slug: name(),
        name: "Policy",
        credential_budget_usd: "5.00",
        credential_budget_window: "daily"
      })

    {_user, scope} = caller("project_admin", project.id)

    assert {:error, :stale_version} =
             Execution.update_project(scope, project.id, %{credential_rpm_limit: 5})

    assert {:error, :forbidden} =
             Execution.update_project(
               scope,
               project.id,
               %{credential_rpm_limit: 100},
               project.revision
             )

    assert {:error, :forbidden} =
             Execution.update_project(
               scope,
               project.id,
               %{credential_budget_usd: nil, credential_budget_window: nil},
               project.revision
             )

    assert {:ok, current} =
             Execution.update_project(scope, project.id, %{
               credential_rpm_limit: 5,
               revision: project.revision
             })

    assert current.revision == project.revision + 1

    assert {:error, :stale_version} =
             Execution.update_project(
               scope,
               project.id,
               %{credential_tpm_limit: 100},
               project.revision
             )

    assert Repo.get!(Execution.Project, project.id).credential_rpm_limit == 5
  end

  test "project_configure cannot change status, content retention or ingest limits" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "OrgOnly"})
    {_user, scope} = caller("project_admin", project.id)

    for attrs <- [
          %{status: "disabled"},
          # mixed with an allowed field, which routes through the full changeset
          %{credential_rpm_limit: 1, status: "disabled"},
          %{credential_rpm_limit: 1, content_tier: "persistent"},
          %{credential_rpm_limit: 1, max_batch_bytes: 1_000}
        ] do
      assert {:error, :forbidden} =
               Execution.update_project(scope, project.id, attrs, project.revision),
             inspect(attrs)
    end

    # The sampling write ignores these fields, so a sampling-only PATCH that
    # carries them (a stale read-modify-write) changes nothing and is not refused.
    for attrs <- [
          %{content_tier: "persistent"},
          %{content_tier: "time_boxed", content_days: 400},
          %{"content_days" => 9},
          %{max_batch_bytes: 1_000},
          %{max_spans_per_batch: 5},
          %{max_attribute_bytes: 10},
          %{spans_per_second: 5}
        ] do
      assert {:ok, _} = Execution.update_project(scope, project.id, attrs, project.revision),
             inspect(attrs)
    end

    assert Repo.get!(Execution.Project, project.id) |> Map.take([:status, :content_tier]) ==
             Map.take(project, [:status, :content_tier])

    # Inside edits and resending current values keep working.
    assert {:ok, updated} =
             Execution.update_project(
               scope,
               project.id,
               %{
                 detail_sample_rate: 0.5,
                 status: project.status,
                 content_tier: project.content_tier
               },
               project.revision
             )

    assert updated.detail_sample_rate == 0.5

    assert {:ok, _} =
             Execution.update_project(
               scope,
               project.id,
               %{credential_rpm_limit: 7},
               updated.revision
             )

    {_owner, owner_scope} = caller("owner")
    current = Repo.get!(Execution.Project, project.id)

    assert {:ok, %{status: "disabled"}} =
             Execution.update_project(
               owner_scope,
               project.id,
               %{status: "disabled"},
               current.revision
             )
  end

  test "database rejects unsafe project reassignment independently of changesets" do
    {:ok, key, _token} = Keys.create_key_system(%{name: name()})
    {:ok, other} = Execution.create_project(%{slug: name(), name: "Other"})

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE virtual_keys SET project_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(other.id), Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end

    assert Repo.get!(Ixway.Gateway.Key, key.id).project_id == key.project_id
  end

  test "named automation may mint only approved service custody, which survives the issuing automation" do
    {custodian, _} = caller()

    {:ok, identity, token} =
      Automation.provision(
        name(),
        [:credential_issue, :project_configure, :operator_manage],
        [],
        DateTime.add(DateTime.utc_now(:second), 60),
        global: true
      )

    scope = Automation.authenticate(token)
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name()})
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), custody_kind: "system"})

    assert {:ok, key, service_token} =
             Keys.create_key(scope, %{
               name: name(),
               custody_kind: "service",
               service_custodian_user_id: custodian.id,
               issued_by_user_id: Ecto.UUID.generate()
             })

    assert key.issued_by_user_id == nil
    {:ok, _} = Automation.revoke(identity.id, identity.revision)
    assert {:ok, _} = Keys.authenticate(service_token)
    Repo.update!(change(custodian, status: "closed"))
    Keys.refresh_key(key.id)
    assert :error = Keys.authenticate(service_token)
  end

  test "credential outcomes identify the actor and exclude plaintext secrets" do
    {user, scope} = caller()
    {:ok, key, token} = Keys.create_key(scope, %{name: name()})
    assert {:error, :forbidden} = Keys.create_key(scope, %{name: name(), custody_kind: "system"})

    allowed =
      Repo.one!(
        from a in AccessAudit, where: a.action == "credential_issue" and a.outcome == "allowed"
      )

    denied =
      Repo.one!(
        from a in AccessAudit, where: a.action == "credential_issue" and a.outcome == "denied"
      )

    assert allowed.actor_id == user.id and denied.actor_id == user.id
    assert allowed.resource_id == key.id
    assert allowed.metadata["project_id"] == key.project_id
    refute inspect(Repo.all(AccessAudit)) =~ token
  end

  test "a rolled-back enclosing command cannot authenticate or audit an uncommitted key as completed" do
    {_user, scope} = caller()

    assert {:error, :cancelled} =
             Commands.run(
               scope,
               fn current -> Access.allowed?(current, :credential_issue) end,
               fn ->
                 {:ok, key, token} = Keys.create_key(scope, %{name: name()})
                 send(self(), {:uncommitted, key.id, token})
                 assert :error = Keys.authenticate(token)
                 Repo.rollback(:cancelled)
               end,
               fn -> {:error, :cancelled} end
             )

    assert_receive {:uncommitted, id, token}
    assert Repo.get(Ixway.Gateway.Key, id) == nil
    assert :error = Keys.authenticate(token)

    refute Repo.exists?(
             from a in AccessAudit,
               where: a.action == "credential_issue" and a.outcome == "allowed"
           )
  end

  test "database checks refuse an incomplete delegated budget even when SQL bypasses changesets" do
    {:ok, project} = Execution.create_project(%{slug: name(), name: "Policy"})

    assert_raise Postgrex.Error, fn ->
      Repo.query!(
        "UPDATE projects SET credential_budget_window = 'daily' WHERE id = $1",
        [Ecto.UUID.dump!(project.id)],
        mode: :savepoint
      )
    end

    assert Repo.get!(Execution.Project, project.id).credential_budget_window == nil
  end
end
