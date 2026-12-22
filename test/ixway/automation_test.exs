defmodule Ixway.AutomationTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures

  alias Ixway.{Access, Automation, Commands, Execution}
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Scope, UserToken}
  alias Ixway.Automation.Identity
  alias Ixway.Operator.{Operation, Operations}

  setup do
    owner = user_fixture(%{role: "owner", people_read: false, content_read: false})
    {:ok, alpha} = Execution.create_project(%{name: "API keys Alpha", slug: unique_name()})
    {:ok, beta} = Execution.create_project(%{name: "API keys Beta", slug: unique_name()})
    %{owner: owner, scope: Scope.for_user(owner), alpha: alpha, beta: beta}
  end

  test "creation fixes human custody and only returns the token once", ctx do
    attrs =
      attrs(ctx.alpha)
      |> Map.merge(%{
        custody_kind: "deployment",
        custodian_user_id: Ecto.UUID.generate(),
        revision: 90,
        status: "revoked",
        token_hash: "forged"
      })

    assert {:ok, key, token} = Automation.create_key(ctx.scope, attrs)
    stored = Repo.get!(Identity, key.id)
    assert stored.custody_kind == "human"
    assert stored.custodian_user_id == ctx.owner.id
    assert stored.revision == 1 and stored.status == "active"
    assert stored.token_hash == :crypto.hash(:sha256, token)
    assert token =~ ~r/^ixa_[A-Za-z0-9_-]{43}$/
    refute Map.has_key?(key, :token_hash)
    refute Map.has_key?(key, :token)
    assert Enum.find(Automation.list_keys(ctx.scope), &(&1.id == key.id)) == key
    refute inspect(Automation.list_keys(ctx.scope)) =~ token
    service = Automation.authenticate(token)
    assert service.actor_type == :service and service.actor_id == key.id
    assert Access.allowed?(service, :query_read, ctx.alpha.id)
    refute Access.allowed?(service, :query_read, ctx.beta.id)
    refute Access.allowed?(service, :query_read)
    refute Access.allowed?(service, :operator_manage)

    audit =
      Repo.one!(
        from a in AccessAudit, where: a.action == "platform_key_create" and a.outcome == "allowed"
      )

    assert audit.actor_id == ctx.owner.id and audit.actor_type == "human"
    refute inspect(audit) =~ token
  end

  test "authentication validates its fetched identity without reading it twice", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    parent = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ixway, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == parent and metadata[:source] == "automation_identities",
          do: send(parent, {:identity_read, ref})
      end,
      nil
    )

    try do
      assert %{actor_id: id} = Automation.authenticate(token)
      assert id == key.id
      assert_received {:identity_read, ^ref}
      refute_received {:identity_read, ^ref}
    after
      :telemetry.detach(ref)
    end
  end

  test "explicit never-expiring keys retain scope and rotation and revocation checks", ctx do
    assert {:ok, key, token} =
             Automation.create_key(ctx.scope, %{attrs(ctx.alpha) | expires_at: nil})

    assert key.expires_at == nil and key.effective_status == "active"
    assert Repo.get!(Identity, key.id).expires_at == nil
    service = Automation.authenticate(token)
    assert Access.allowed?(service, :query_read, ctx.alpha.id)
    refute Access.allowed?(service, :query_read, ctx.beta.id)
    assert Automation.current_scope(key.id, key.revision).actor_id == key.id
    assert Automation.projects(service, :query_read) == [ctx.alpha.id]

    assert {:ok, rotated, replacement} = Automation.rotate_key(ctx.scope, key.id, 1)
    assert rotated.expires_at == nil and rotated.revision == 2
    refute Automation.authenticate(token)
    refute Access.current(service)
    replacement_scope = Automation.authenticate(replacement)
    assert Access.allowed?(replacement_scope, :query_read, ctx.alpha.id)
    assert {:error, :stale_version} = Automation.revoke_key(ctx.scope, key.id, 1)
    assert {:ok, revoked} = Automation.revoke_key(ctx.scope, key.id, 2)
    assert revoked.expires_at == nil and revoked.effective_status == "revoked"
    refute Automation.authenticate(replacement)
    refute Access.allowed?(replacement_scope, :query_read, ctx.alpha.id)
  end

  test "never expire must be explicit and malformed creation dates never mint immortal keys",
       ctx do
    for malformed <- [:missing, "", "   ", "invalid", "infinity", "-infinity"] do
      input =
        if malformed == :missing,
          do: Map.delete(attrs(ctx.alpha), :expires_at),
          else: %{attrs(ctx.alpha) | expires_at: malformed}

      assert {:error, cs} = Automation.create_key(ctx.scope, input)
      assert errors_on(cs).expires_at != []
    end

    assert Repo.aggregate(Identity, :count) == 0

    string_attrs = Map.new(attrs(ctx.alpha), fn {key, value} -> {to_string(key), value} end)

    assert {:ok, %{expires_at: nil}, _token} =
             Automation.create_key(ctx.scope, Map.put(string_attrs, "expires_at", nil))
  end

  test "expiry edits distinguish omission from explicit never expire and validate finite dates",
       ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    retained = Automation.authenticate(token)

    assert {:ok, nonexpiring} =
             Automation.update_key(ctx.scope, key.id, %{"expires_at" => nil}, 1)

    assert nonexpiring.expires_at == nil and nonexpiring.revision == 2
    refute Access.current(retained)
    assert Automation.authenticate(token)

    assert {:ok, renamed} =
             Automation.update_key(ctx.scope, key.id, %{name: unique_name()}, 2)

    assert renamed.expires_at == nil and renamed.revision == 3

    for invalid <- [
          "",
          "   ",
          "invalid",
          DateTime.add(DateTime.utc_now(:second), -1),
          DateTime.add(DateTime.utc_now(:second), 366, :day)
        ] do
      assert {:error, cs} =
               Automation.update_key(ctx.scope, key.id, %{expires_at: invalid}, 3)

      assert errors_on(cs).expires_at != []
    end

    expiry = DateTime.add(DateTime.utc_now(:second), 3_600)
    assert {:ok, finite} = Automation.update_key(ctx.scope, key.id, %{expires_at: expiry}, 3)
    assert finite.expires_at == expiry and finite.revision == 4
    assert Automation.authenticate(token)

    assert {:error, _} = Automation.update_key(ctx.scope, key.id, %{expires_at: ""}, 4)
    assert Repo.get!(Identity, key.id).expires_at == expiry
  end

  test "never-expiring credentials still lose current custody and project authority", ctx do
    {:ok, key, token} =
      Automation.create_key(ctx.scope, %{attrs(ctx.alpha) | expires_at: nil})

    retained = Automation.authenticate(token)
    Repo.update!(change(ctx.alpha, status: "disabled"))
    refute Automation.authenticate(token)
    refute Access.allowed?(retained, :query_read, ctx.alpha.id)
    assert Automation.projects(retained, :query_read) == []

    Repo.update!(change(Repo.reload!(ctx.alpha), status: "active"))
    assert Automation.authenticate(token)
    operator = user_fixture(%{role: "operator"}) |> Scope.for_user()
    Repo.update!(change(ctx.owner, status: "suspended"))
    refute Automation.authenticate(token)
    refute Access.allowed?(retained, :query_read, ctx.alpha.id)

    assert Enum.find(Automation.list_keys(operator), &(&1.id == key.id)).effective_status ==
             "blocked"

    assert {:error, :inactive_custodian} = Automation.rotate_key(operator, key.id, 1)
    assert {:ok, _revoked} = Automation.revoke_key(operator, key.id, 1)
  end

  test "SQL permits no expiry but still rejects positive and negative infinity", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))

    Repo.query!(
      "UPDATE automation_identities SET expires_at = NULL WHERE id = $1",
      [Ecto.UUID.dump!(key.id)]
    )

    assert Repo.get!(Identity, key.id).expires_at == nil
    assert Automation.authenticate(token)

    for infinite <- ["infinity", "-infinity"] do
      assert_raise Postgrex.Error, ~r/automation_expiry_finite/, fn ->
        Repo.query!(
          "UPDATE automation_identities SET expires_at = $1::text::timestamp WHERE id = $2",
          [infinite, Ecto.UUID.dump!(key.id)],
          mode: :savepoint
        )
      end
    end

    assert Repo.get!(Identity, key.id).expires_at == nil
  end

  test "only current human deployment administrators can manage platform keys", ctx do
    member = user_fixture(%{role: "member"})
    forged = %{Scope.for_user(member) | role: "owner", permissions: MapSet.new(Access.actions())}

    for caller <- [nil, forged, Access.deployment_operator()] do
      assert {:error, :forbidden} = Automation.create_key(caller, attrs(ctx.alpha))
      assert Automation.list_keys(caller) == []
    end

    {:ok, key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, actions: [:operator_manage, :operator_read]}
      )

    service = Automation.authenticate(token)
    assert {:error, :forbidden} = Automation.create_key(service, attrs(ctx.alpha))
    assert {:error, :forbidden} = Automation.revoke_key(service, key.id, key.revision)
    Repo.update!(change(ctx.owner, role: "member"))
    assert {:error, :forbidden} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    assert Automation.list_keys(ctx.scope) == []
  end

  test "global scope is explicit and a read capability does not grant mutation", ctx do
    {:ok, _key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, project_ids: [], actions: [:query_read]}
      )

    service = Automation.authenticate(token)
    assert Access.allowed?(service, :query_read)
    assert Access.allowed?(service, :query_read, ctx.beta.id)
    refute Access.allowed?(service, :operator_manage)
    refute Access.allowed?(service, :credential_issue, ctx.alpha.id)

    assert Access.projects(service, :query_read) ==
             Enum.sort(Access.projects(ctx.scope, :query_read))

    refute Enum.any?(Automation.scope_choices(), &(&1.action in ["model_dispatch", "self_read"]))
  end

  test "invalid projects, empty or unknown capabilities and invalid expiry never mint keys",
       ctx do
    invalid = [
      %{project_ids: []},
      %{project_ids: nil},
      %{global: nil},
      %{actions: nil},
      %{project_ids: [Ecto.UUID.generate()]},
      %{project_ids: ["bad-uuid"]},
      %{actions: []},
      %{actions: ["model_dispatch"]},
      %{actions: [%{"query_read" => true}]},
      %{actions: ["self_read"]},
      %{expires_at: DateTime.add(DateTime.utc_now(:second), -1)},
      %{expires_at: DateTime.add(DateTime.utc_now(:second), 366, :day)},
      %{expires_at: "invalid"},
      %{name: "   "},
      %{name: "a" <> String.duplicate("\u0301", 130)}
    ]

    for changes <- invalid do
      assert {:error, %Ecto.Changeset{}} =
               Automation.create_key(ctx.scope, Map.merge(attrs(ctx.alpha), changes))
    end

    assert Repo.aggregate(Identity, :count) == 0
    Repo.update!(change(ctx.alpha, status: "disabled"))
    assert {:error, cs} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    assert errors_on(cs).project_ids == ["contains an inactive or unknown project"]
  end

  test "issuance cannot grant disclosure the issuer does not have", ctx do
    for action <- [:people_read, :content_read, :export_content] do
      if action == :export_content, do: Repo.update!(change(ctx.owner, export_content: false))

      assert {:error, cs} =
               Automation.create_key(
                 ctx.scope,
                 %{attrs(ctx.alpha) | actions: [action]}
               )

      assert errors_on(cs).actions == ["exceeds current custodian or issuer permissions"]
    end
  end

  test "stale persisted assurance keeps metadata readable and blocks all lifecycle writes", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))

    Repo.update_all(from(t in UserToken, where: t.id == ^ctx.scope.auth_session_id),
      set: [
        authenticated_method: "magic_link",
        mfa_verified_at: nil
      ]
    )

    forged = %{
      ctx.scope
      | authenticated_at: DateTime.utc_now(:second),
        mfa_verified_at: DateTime.utc_now(:second)
    }

    assert Enum.any?(Automation.list_keys(forged), &(&1.id == key.id))
    assert {:error, :forbidden} = Automation.create_key(forged, attrs(ctx.alpha))
    assert {:error, :forbidden} = Automation.update_key(forged, key.id, %{name: "changed"}, 1)
    assert {:error, :forbidden} = Automation.rotate_key(forged, key.id, 1)
    assert {:error, :forbidden} = Automation.revoke_key(forged, key.id, 1)
    assert Repo.get!(Identity, key.id).revision == 1
    assert Automation.authenticate(token)
  end

  test "current project membership attenuates a custodian's retained scoped key", ctx do
    {:ok, key, token} =
      Automation.create_key(
        ctx.scope,
        %{
          attrs(ctx.alpha)
          | project_ids: [ctx.alpha.id, ctx.beta.id],
            actions: [:query_read, :aggregate_read]
        }
      )

    stale_service = Automation.authenticate(token)

    grant =
      Repo.insert!(%AccessGrant{user_id: ctx.owner.id, project_id: ctx.alpha.id, role: "analyst"})

    Repo.update!(change(ctx.owner, role: "analyst"))
    assert Access.allowed?(stale_service, :aggregate_read, ctx.alpha.id)
    refute Access.allowed?(stale_service, :aggregate_read, ctx.beta.id)
    assert Access.projects(stale_service, :query_read) == [ctx.alpha.id]
    Repo.update!(change(grant, expires_at: DateTime.add(DateTime.utc_now(:second), -1)))
    refute Automation.authenticate(token)
    refute Access.allowed?(stale_service, :query_read, ctx.alpha.id)
    assert Repo.get!(Identity, key.id).project_ids == Enum.sort([ctx.alpha.id, ctx.beta.id])
  end

  test "a global key loses authority if its custodian loses a global role", ctx do
    {:ok, _key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, project_ids: []}
      )

    stale_service = Automation.authenticate(token)

    Repo.insert!(%AccessGrant{
      user_id: ctx.owner.id,
      project_id: ctx.alpha.id,
      role: "project_admin"
    })

    Repo.update!(change(ctx.owner, role: "project_admin"))
    refute Automation.authenticate(token)
    refute Access.allowed?(stale_service, :query_read)
    assert Access.projects(stale_service, :query_read) == []
  end

  test "disclosure withdrawal attenuates existing services without requiring custodian browser assurance",
       ctx do
    Repo.update!(change(ctx.owner, people_read: true))

    {:ok, key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | actions: [:query_read, :aggregate_read, :people_read]}
      )

    stale_service = Automation.authenticate(token)
    Repo.delete_all(from t in UserToken, where: t.user_id == ^ctx.owner.id)
    assert Access.allowed?(stale_service, :people_read, ctx.alpha.id)
    Repo.update!(change(Repo.reload!(ctx.owner), people_read: false))
    refute Access.allowed?(stale_service, :people_read, ctx.alpha.id)
    assert Access.allowed?(stale_service, :aggregate_read, ctx.alpha.id)
    current_owner = authenticated_fixture(Repo.reload!(ctx.owner)) |> Scope.for_user()
    listed = Enum.find(Automation.list_keys(current_owner), &(&1.id == key.id))
    assert listed.effective_actions == ["aggregate_read", "query_read"]
  end

  test "suspension blocks authentication and retained scopes; another administrator can revoke",
       ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    stale_service = Automation.authenticate(token)
    operator = user_fixture(%{role: "operator"}) |> Scope.for_user()
    Repo.update!(change(ctx.owner, status: "suspended"))
    refute Automation.authenticate(token)
    refute Access.allowed?(stale_service, :query_read, ctx.alpha.id)

    assert Enum.find(Automation.list_keys(operator), &(&1.id == key.id)).effective_status ==
             "blocked"

    assert {:error, :inactive_custodian} = Automation.rotate_key(operator, key.id, 1)
    assert {:ok, %{status: "revoked", revision: 2}} = Automation.revoke_key(operator, key.id, 1)
  end

  test "project disablement and key expiry deny new authentication", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    stale = Automation.authenticate(token)
    Repo.update!(change(ctx.alpha, status: "disabled"))
    refute Automation.authenticate(token)
    assert Access.projects(stale, :query_read) == []
    Repo.update!(change(Repo.reload!(ctx.alpha), status: "active"))
    assert Automation.authenticate(token)

    Repo.update!(
      change(Repo.get!(Identity, key.id), expires_at: DateTime.add(DateTime.utc_now(:second), -1))
    )

    refute Automation.authenticate(token)

    assert Enum.find(Automation.list_keys(ctx.scope), &(&1.id == key.id)).effective_status ==
             "expired"

    assert {:ok, %{status: "revoked"}} = Automation.revoke_key(ctx.scope, key.id, 1)
  end

  test "rotation replaces the token, fences old scopes and rejects stale lifecycle updates",
       ctx do
    {:ok, key, old_token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    old_scope = Automation.authenticate(old_token)
    assert {:ok, rotated, token} = Automation.rotate_key(ctx.scope, key.id, key.revision)
    assert token != old_token and rotated.revision == 2
    assert rotated.rotated_at != nil and rotated.expires_at == key.expires_at
    refute Automation.authenticate(old_token)
    refute Access.current(old_scope)
    refute Access.scope(old_scope)
    refute Automation.allowed?(old_scope, :query_read, ctx.alpha.id)
    assert Automation.projects(old_scope, :query_read) == []
    assert Access.allowed?(Automation.authenticate(token), :query_read, ctx.alpha.id)
    assert {:error, :stale_version} = Automation.rotate_key(ctx.scope, key.id, 1)

    assert {:error, :stale_version} =
             Automation.update_key(ctx.scope, key.id, %{name: "stale"}, 1)

    assert {:error, :stale_version} = Automation.revoke_key(ctx.scope, key.id, 1)
    assert {:ok, %{revision: 3}} = Automation.revoke_key(ctx.scope, key.id, 2)
    refute Automation.authenticate(token)
  end

  test "updating scopes rechecks both issuer and the immutable custodian", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))

    assert {:error, cs} =
             Automation.update_key(ctx.scope, key.id, %{actions: [:query_read, :content_read]}, 1)

    assert errors_on(cs).actions == ["exceeds current custodian or issuer permissions"]

    assert {:ok, updated} =
             Automation.update_key(
               ctx.scope,
               key.id,
               %{
                 name: "renamed-#{unique_name()}",
                 actions: [:aggregate_read],
                 custody_kind: "deployment",
                 custodian_user_id: Ecto.UUID.generate()
               },
               1
             )

    assert updated.custodian_user_id == ctx.owner.id and updated.custody_kind == "human"
    assert updated.revision == 2
    service = Automation.authenticate(token)
    assert Access.allowed?(service, :aggregate_read, ctx.alpha.id)
    refute Access.allowed?(service, :query_read, ctx.alpha.id)
    operator = user_fixture(%{role: "operator", content_read: true}) |> Scope.for_user()
    assert {:error, _} = Automation.update_key(operator, key.id, %{actions: [:content_read]}, 2)
  end

  test "queued service actors pin their revision and rotation cancels already queued maintenance",
       ctx do
    {:ok, key, old_token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, project_ids: [], actions: [:maintenance_run]}
      )

    service = Automation.authenticate(old_token)
    actor = Commands.actor(service)
    assert actor["authority_access_version"] == 1
    assert Commands.actor_scope(actor).actor_id == key.id
    refute Commands.actor_scope(Map.delete(actor, "authority_access_version"))
    {:ok, queued} = Operations.request(service, "verify_chain", %{}, "test")
    assert queued.params["authority_access_version"] == 1
    assert {:ok, _rotated, token} = Automation.rotate_key(ctx.scope, key.id, 1)
    refute Commands.actor_scope(actor)
    assert :ok = Operations.perform(queued.id)
    assert Repo.get!(Operation, queued.id).error_code == "authority_revoked"
    {:ok, next} = Operations.request(Automation.authenticate(token), "verify_chain", %{}, "test")
    assert :ok = Operations.perform(next.id)
    assert Repo.get!(Operation, next.id).status == "succeeded"
  end

  test "legacy queued service maintenance without a revision fails closed", ctx do
    {:ok, _key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, project_ids: [], actions: [:maintenance_run]}
      )

    {:ok, queued} =
      Operations.request(Automation.authenticate(token), "verify_chain", %{}, "test")

    Repo.update!(change(queued, params: Map.delete(queued.params, "authority_access_version")))
    assert :ok = Operations.perform(queued.id)
    assert Repo.get!(Operation, queued.id).error_code == "authority_revoked"
  end

  test "revoked or malformed keys cannot be revived or queried by lifecycle commands", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    assert {:ok, revoked} = Automation.revoke_key(ctx.scope, key.id, 1)
    assert {:error, :revoked} = Automation.rotate_key(ctx.scope, key.id, revoked.revision)

    assert {:error, :revoked} =
             Automation.update_key(ctx.scope, key.id, %{status: "active"}, revoked.revision)

    assert {:error, :not_found} = Automation.revoke_key(ctx.scope, "not-a-uuid", 1)
    assert {:error, :stale_version} = Automation.revoke_key(ctx.scope, key.id, nil)
    refute Automation.authenticate(token)

    for presented <- [
          nil,
          "ixk_" <> String.duplicate("a", 43),
          "ixa_short",
          String.duplicate("a", 100_000)
        ] do
      refute Automation.authenticate(presented)
    end
  end

  test "custody is immutable even through a direct database write", ctx do
    {:ok, key, _token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    other = user_fixture(%{role: "owner"})

    assert_raise Postgrex.Error, ~r/Platform key custody is immutable/, fn ->
      Repo.query!(
        "UPDATE automation_identities SET custodian_user_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(other.id), Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end

    assert Repo.get!(Identity, key.id).custodian_user_id == ctx.owner.id
  end

  test "SQL cannot reactivate revoked keys or store malformed authority state", ctx do
    {:ok, key, token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))
    assert {:ok, _} = Automation.revoke_key(ctx.scope, key.id, 1)

    assert_raise Postgrex.Error, ~r/A revoked platform key cannot be reactivated/, fn ->
      Repo.query!(
        "UPDATE automation_identities SET status = 'active' WHERE id = $1",
        [Ecto.UUID.dump!(key.id)],
        mode: :savepoint
      )
    end

    {:ok, active, _token} = Automation.create_key(ctx.scope, attrs(ctx.alpha))

    for assignment <- [
          "revision = 0",
          "status = 'unknown'",
          "token_hash = '\\x00'::bytea",
          "expires_at = 'infinity'::timestamp"
        ] do
      assert_raise Postgrex.Error, fn ->
        Repo.query!(
          "UPDATE automation_identities SET #{assignment} WHERE id = $1",
          [Ecto.UUID.dump!(active.id)],
          mode: :savepoint
        )
      end
    end

    refute Automation.authenticate(token)
    assert Repo.get!(Identity, key.id).status == "revoked"
  end

  test "unrecognized persisted capability names never become authority", ctx do
    {:ok, key, token} =
      Automation.create_key(
        ctx.scope,
        %{attrs(ctx.alpha) | global: true, project_ids: []}
      )

    Repo.update!(change(Repo.get!(Identity, key.id), actions: ["query_read", "model_dispatch"]))
    service = Automation.authenticate(token)
    assert Access.allowed?(service, :query_read)
    refute Access.allowed?(service, :model_dispatch)
    refute Automation.allowed?(service, :model_dispatch, ctx.alpha.id)
    assert Automation.projects(service, :model_dispatch) == []
  end

  test "CLI automation preserves deployment custody and existing return shapes", ctx do
    expiry = DateTime.add(DateTime.utc_now(:second), 3_600)

    assert {:ok, key, token} =
             Automation.provision(unique_name(), [:query_read], [ctx.alpha.id], expiry)

    assert key.custody_kind == "deployment" and is_nil(key.custodian_user_id)
    Repo.update!(change(ctx.owner, status: "suspended"))
    assert Automation.authenticate(token)
    assert {:error, :stale_version} = Automation.revoke(key.id, 0)
    assert {:ok, %Identity{status: "revoked", revision: 2}} = Automation.revoke(key.id, 1)
    refute Automation.authenticate(token)
  end

  defp attrs(project),
    do: %{
      name: unique_name(),
      actions: [:query_read],
      project_ids: [project.id],
      global: false,
      expires_at: DateTime.add(DateTime.utc_now(:second), 3_600)
    }

  defp unique_name, do: "platform-#{System.unique_integer([:positive])}"
end
