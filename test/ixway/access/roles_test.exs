defmodule Ixway.Access.RolesTest do
  @moduledoc "ADR-0214 and ADR-0215: new roles, Configure actions, unit grants, presets, audit reader."
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  import Ecto.Query

  alias Ixway.{Access, Execution, Org}
  alias Ixway.Access.Presets
  alias Ixway.Accounts.{AccessAudit, AccessGrant, Scope, UnitGrant, User, UserToken}
  alias Ixway.Gateway.Key

  @configure ~w(configure_gateway configure_pricing configure_organization configure_privacy configure_intelligence configure_signin operate_instance)a

  setup do
    {:ok, project} =
      Execution.create_project(%{slug: "roles-#{Ecto.UUID.generate()}", name: "Roles"})

    %{project: project}
  end

  defp person(role, attrs \\ %{}) do
    base = %{
      role: role,
      people_read: false,
      content_read: false,
      export_aggregate: false,
      export_content: false
    }

    user_fixture(Map.merge(base, attrs))
  end

  defp scope(user), do: Scope.for_user(user)

  defp stale!(user) do
    old = DateTime.add(DateTime.utc_now(:second), -86_400)

    Repo.update_all(from(t in UserToken, where: t.id == ^user.auth_session_id),
      set: [authenticated_at: old, mfa_verified_at: old]
    )
  end

  defp unit!(name, parent \\ nil) do
    {:ok, unit} = Org.create_unit(%{name: name, parent_id: parent && parent.id})
    unit
  end

  defp tree do
    root = unit!("Eng #{System.unique_integer([:positive])}")
    child = unit!("Platform", root)
    leaf = unit!("Infra", child)
    other = unit!("Sales #{System.unique_integer([:positive])}")
    %{root: root, child: child, leaf: leaf, other: other}
  end

  describe "Configure actions" do
    test "operators hold every area except privacy; owners hold all; others hold none" do
      operator = scope(person("operator"))
      owner = scope(person("owner"))
      member = scope(person("member"))

      for action <- @configure do
        assert Access.allowed?(owner, action)
        assert Access.allowed?(operator, action) == (action != :configure_privacy)
        refute Access.allowed?(member, action)
      end

      assert Access.allowed?(operator, :operator_manage)
      refute Access.allowed?(scope(person("security_admin")), :operator_manage)
    end

    test "each Configure action needs fresh assurance" do
      holders = %{
        "owner" => @configure,
        "operator" => @configure -- [:configure_privacy],
        "finance" => [:configure_pricing],
        "security_admin" => [:configure_privacy, :configure_signin]
      }

      for {role, actions} <- holders, action <- actions do
        user = person(role)
        assert Access.allowed?(scope(user), action), "#{role} #{action} fresh"
        stale!(user)
        refute Access.allowed?(scope(user), action), "#{role} #{action} stale"
      end
    end

    test "a unit-scoped finance account holds no Configure capability" do
      finance = person("finance")
      assert Access.allowed?(scope(finance), :configure_pricing)
      Repo.update!(Ecto.Changeset.change(finance, unit_scoped: true))
      refute Access.allowed?(scope(finance), :configure_pricing)
    end
  end

  describe "finance never holds content" do
    test "the setters refuse it", ctx do
      owner = scope(person("owner"))
      finance = person("finance")

      for bit <- [:content_read, :export_content] do
        assert {:error, :forbidden} =
                 Access.update_user(owner, finance.id, %{bit => true}, finance.access_version)

        assert {:error, :forbidden} =
                 Access.put_grant(
                   owner,
                   finance.id,
                   Map.merge(%{project_id: ctx.project.id, role: "analyst"}, %{bit => true})
                 )
      end

      assert {:error, :forbidden} =
               Access.invite(owner, %{
                 email: unique_user_email(),
                 role: "finance",
                 content_read: true
               })

      leader = person("leader", %{content_read: true})

      assert {:error, :forbidden} =
               Access.update_user(owner, leader.id, %{role: "finance"}, leader.access_version)

      assert Repo.get!(User, finance.id).content_read == false
    end

    test "a stored bit or grant is ignored", ctx do
      finance = person("finance", %{content_read: true, export_content: true})

      Repo.insert!(%AccessGrant{
        user_id: finance.id,
        project_id: ctx.project.id,
        role: "analyst",
        content_read: true
      })

      for project <- [nil, ctx.project.id] do
        refute Access.allowed?(scope(finance), :content_read, project)
        refute Access.allowed?(scope(finance), :export_content, project)
      end
    end

    test "people_read is available when granted" do
      finance = person("finance", %{people_read: true})
      assert Access.allowed?(scope(finance), :people_read)
      refute Access.allowed?(scope(person("finance")), :people_read)
    end
  end

  describe "security administrator restrictions" do
    setup do
      admin = person("security_admin", %{people_read: true})
      %{admin: admin, scope: scope(admin), owner: person("owner"), member: person("member")}
    end

    test "cannot assign or remove the owner role, or touch an owner", ctx do
      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.member.id,
                 %{role: "owner"},
                 ctx.member.access_version
               )

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.owner.id,
                 %{role: "member"},
                 ctx.owner.access_version
               )

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.owner.id,
                 %{status: "suspended"},
                 ctx.owner.access_version
               )

      assert Repo.get!(User, ctx.owner.id).role == "owner"
      assert Repo.get!(User, ctx.member.id).role == "member"
    end

    test "cannot change their own role or grants", ctx do
      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.admin.id,
                 %{role: "operator"},
                 ctx.admin.access_version
               )

      {:ok, project} =
        Execution.create_project(%{slug: "self-#{Ecto.UUID.generate()}", name: "S"})

      assert {:error, :forbidden} =
               Access.put_grant(ctx.scope, ctx.admin.id, %{
                 project_id: project.id,
                 role: "analyst"
               })

      grant =
        Repo.insert!(%AccessGrant{user_id: ctx.admin.id, project_id: project.id, role: "analyst"})

      assert {:error, :forbidden} = Access.revoke_grant(ctx.scope, grant.id, grant.lock_version)
      assert Repo.get!(User, ctx.admin.id).role == "security_admin"
    end

    test "cannot grant a disclosure bit they lack, but can pass on one they hold", ctx do
      leader = person("leader")

      for bit <- [:content_read, :export_aggregate, :export_content] do
        assert {:error, :forbidden} =
                 Access.update_user(ctx.scope, leader.id, %{bit => true}, leader.access_version)
      end

      assert {:ok, updated} =
               Access.update_user(
                 ctx.scope,
                 leader.id,
                 %{people_read: true},
                 leader.access_version
               )

      assert updated.people_read

      stale = person("leader", %{content_read: true})

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.member.id,
                 %{role: "leader", content_read: true},
                 ctx.member.access_version
               )

      assert Repo.get!(User, stale.id).content_read
    end

    test "a stored bit does not activate through a role change they could not grant", ctx do
      member = person("member", %{content_read: true})

      assert {:error, :forbidden} =
               Access.update_user(ctx.scope, member.id, %{role: "leader"}, member.access_version)
    end

    test "cannot grant security_admin to anyone; only an owner can", ctx do
      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.member.id,
                 %{role: "security_admin"},
                 ctx.member.access_version
               )

      for role <- ~w(owner security_admin) do
        assert {:error, :forbidden} =
                 Access.invite(ctx.scope, %{email: unique_user_email(), role: role})
      end

      assert {:ok, {_, _}} =
               Access.invite(ctx.scope, %{email: unique_user_email(), role: "finance"})

      assert {:ok, %{role: "security_admin"}} =
               Access.update_user(
                 scope(ctx.owner),
                 ctx.member.id,
                 %{role: "security_admin"},
                 ctx.member.access_version
               )
    end

    test "cannot invite or promote an operator; only an owner can", ctx do
      assert {:error, :forbidden} =
               Access.invite(ctx.scope, %{email: unique_user_email(), role: "operator"})

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.scope,
                 ctx.member.id,
                 %{role: "operator"},
                 ctx.member.access_version
               )

      assert Repo.get!(User, ctx.member.id).role == "member"

      assert {:ok, {_, _}} =
               Access.invite(scope(ctx.owner), %{email: unique_user_email(), role: "operator"})

      assert {:ok, %{role: "operator"}} =
               Access.update_user(
                 scope(ctx.owner),
                 ctx.member.id,
                 %{role: "operator"},
                 ctx.member.access_version
               )
    end

    test "delegable roles hold no operator power", _ctx do
      assert Enum.sort(Access.security_delegable_roles()) ==
               Enum.sort(~w(project_admin analyst member finance leader))
    end

    test "can manage ordinary accounts and project grants", ctx do
      {:ok, project} = Execution.create_project(%{slug: "sa-#{Ecto.UUID.generate()}", name: "SA"})

      assert {:ok, %{role: "leader"}} =
               Access.update_user(
                 ctx.scope,
                 ctx.member.id,
                 %{role: "leader"},
                 ctx.member.access_version
               )

      assert {:ok, _} =
               Access.put_grant(ctx.scope, ctx.member.id, %{
                 project_id: project.id,
                 role: "analyst"
               })

      assert {:error, :forbidden} =
               Access.put_grant(
                 ctx.scope,
                 ctx.member.id,
                 %{
                   project_id: project.id,
                   role: "analyst",
                   content_read: true
                 },
                 1
               )
    end

    test "holds exactly the Configure and operator actions its role lists", ctx do
      allowed =
        ~w(access_manage secret_manage configure_privacy configure_signin operator_read aggregate_read query_read self_read)a

      for action <- Access.actions() do
        assert Access.allowed?(ctx.scope, action) == (action in allowed or action == :people_read),
               "security_admin #{action}"
      end
    end
  end

  describe "unit grants" do
    setup do
      units = tree()
      leader = person("leader")
      Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))
      owner = scope(person("owner"))
      Map.merge(units, %{leader: leader, owner: owner})
    end

    test "cover descendants, not siblings or parents", ctx do
      assert {:ok, _} = Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.child.id)

      assert {:units, ids} = Access.read_population(scope(ctx.leader))
      assert ids == Enum.sort([ctx.child.id, ctx.leaf.id])
      refute ctx.root.id in ids
      refute ctx.other.id in ids
    end

    test "a reorganization moves what a grant covers", ctx do
      assert {:ok, _} = Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.other.id)
      assert {:units, [only]} = Access.read_population(scope(ctx.leader))
      assert only == ctx.other.id

      Repo.update_all(from(u in Ixway.Org.Unit, where: u.id == ^ctx.leaf.id),
        set: [parent_id: ctx.other.id]
      )

      assert {:units, ids} = Access.read_population(scope(ctx.leader))
      assert ctx.leaf.id in ids
    end

    test "an expired grant reads nothing; an empty scope reads nothing", ctx do
      assert {:units, []} = Access.read_population(scope(ctx.leader))
      refute Access.allowed?(scope(ctx.leader), :aggregate_read)

      Repo.insert!(%UnitGrant{
        user_id: ctx.leader.id,
        org_unit_id: ctx.root.id,
        expires_at: DateTime.add(DateTime.utc_now(:second), -60)
      })

      assert {:units, []} = Access.read_population(scope(ctx.leader))
      assert scope(ctx.leader).unit_grants == []
      refute Access.allowed?(scope(ctx.leader), :aggregate_read)
    end

    test "a live grant admits aggregate_read without any project", ctx do
      {:ok, project} = Execution.create_project(%{slug: "u-#{Ecto.UUID.generate()}", name: "U"})
      assert {:ok, _} = Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.root.id)

      assert Access.allowed?(scope(ctx.leader), :aggregate_read)
      assert Access.allowed?(scope(ctx.leader), :query_read)
      refute Access.allowed?(scope(ctx.leader), :aggregate_read, project.id)
      assert Access.aggregate_projects(scope(ctx.leader)) == []

      for action <- @configure ++ [:access_manage, :operator_manage, :secret_manage] do
        refute Access.allowed?(scope(ctx.leader), action)
      end
    end

    test "disclosure applies inside the unit, never to a project" do
      units = tree()
      owner = scope(person("owner"))
      leader = person("leader", %{people_read: true})
      Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))

      refute Access.allowed?(scope(leader), :people_read)
      assert {:ok, _} = Access.put_unit_grant(owner, leader.id, units.root.id)
      assert Access.allowed?(scope(leader), :people_read)
      refute Access.allowed?(scope(leader), :content_read)
    end

    test "grants are inert unless the account is unit scoped", ctx do
      other = person("leader")
      assert {:ok, _} = Access.put_unit_grant(ctx.owner, other.id, ctx.root.id)
      assert :org = Access.read_population(scope(other))
    end

    test "creation, replacement and revocation are audited, versioned and authorized", ctx do
      before = Repo.get!(User, ctx.leader.id).access_version
      expiry = DateTime.add(DateTime.utc_now(:second), 3600)

      assert {:ok, grant} = Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.root.id)
      assert Repo.get!(User, ctx.leader.id).access_version == before + 1

      assert {:ok, again} =
               Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.root.id, %{expires_at: expiry})

      assert again.id == grant.id
      assert again.expires_at == expiry
      assert Repo.get!(User, ctx.leader.id).access_version == before + 2

      assert {:ok, _} = Access.revoke_unit_grant(ctx.owner, grant.id)
      assert Repo.get!(User, ctx.leader.id).access_version == before + 3
      assert Repo.aggregate(from(g in UnitGrant, where: g.user_id == ^ctx.leader.id), :count) == 0

      actions =
        Repo.all(
          from a in AccessAudit,
            where: a.resource_id == ^grant.id,
            order_by: a.inserted_at,
            select: {a.action, a.outcome, a.metadata["user_id"], a.metadata["unit_id"]}
        )

      assert Enum.sort(actions) ==
               Enum.sort([
                 {"unit_grant_put", "allowed", ctx.leader.id, ctx.root.id},
                 {"unit_grant_put", "allowed", ctx.leader.id, ctx.root.id},
                 {"unit_grant_revoke", "allowed", ctx.leader.id, ctx.root.id}
               ])
    end

    test "only access managers with fresh assurance may write them; the target must be unit-capable",
         ctx do
      for role <- ~w(operator member project_admin analyst finance leader) do
        refute match?(
                 {:ok, _},
                 Access.put_unit_grant(scope(person(role)), ctx.leader.id, ctx.root.id)
               ),
               "#{role} must not grant units"
      end

      assert {:error, :forbidden} =
               Access.put_unit_grant(ctx.owner, person("member").id, ctx.root.id)

      assert {:error, :forbidden} =
               Access.put_unit_grant(ctx.owner, person("operator").id, ctx.root.id)

      assert {:error, :not_found} =
               Access.put_unit_grant(ctx.owner, ctx.leader.id, Ecto.UUID.generate())

      assert {:error, %Ecto.Changeset{}} =
               Access.put_unit_grant(ctx.owner, ctx.leader.id, ctx.root.id, %{
                 expires_at: DateTime.add(DateTime.utc_now(:second), -5)
               })

      stale = person("owner")
      stale!(stale)

      assert {:error, :forbidden} =
               Access.put_unit_grant(scope(stale), ctx.leader.id, ctx.root.id)

      admin = person("security_admin")
      assert {:ok, _} = Access.put_unit_grant(scope(admin), ctx.leader.id, ctx.root.id)

      selfish = person("analyst")
      assert {:error, :forbidden} = Access.put_unit_grant(scope(admin), admin.id, ctx.root.id)
      assert Repo.get!(User, selfish.id).role == "analyst"
    end

    test "unit_scoped is refused for roles a unit cannot scope", ctx do
      operator = person("operator")

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.owner,
                 operator.id,
                 %{unit_scoped: true},
                 operator.access_version
               )

      assert {:ok, %{unit_scoped: false}} =
               Access.update_user(
                 ctx.owner,
                 ctx.leader.id,
                 %{role: "leader", unit_scoped: false},
                 Repo.get!(User, ctx.leader.id).access_version
               )

      current = Repo.get!(User, ctx.leader.id)

      assert {:error, :forbidden} =
               Access.update_user(
                 ctx.owner,
                 current.id,
                 %{unit_scoped: true, role: "member"},
                 current.access_version
               )
    end
  end

  describe "read_population/1" do
    test "resolves each kind of caller", ctx do
      assert :org = Access.read_population(scope(person("owner")))
      assert :org = Access.read_population(scope(person("operator")))
      assert :org = Access.read_population(scope(person("finance")))
      assert :org = Access.read_population(scope(person("leader")))
      assert :org = Access.read_population(scope(person("security_admin")))
      assert :org = Access.read_population(Access.deployment_operator())
      assert :self = Access.read_population(scope(person("member")))
      assert :self = Access.read_population(nil)

      analyst = person("analyst")
      Repo.insert!(%AccessGrant{user_id: analyst.id, project_id: ctx.project.id, role: "analyst"})
      assert {:projects, [id]} = Access.read_population(scope(analyst))
      assert id == ctx.project.id

      member = person("member")
      Repo.insert!(%AccessGrant{user_id: member.id, project_id: ctx.project.id, role: "member"})
      assert :self = Access.read_population(scope(member))

      suspended = person("owner")
      s = scope(suspended)
      Repo.update!(Ecto.Changeset.change(suspended, status: "suspended"))
      assert :self = Access.read_population(s)
    end
  end

  describe "presets" do
    setup do
      %{owner: scope(person("owner"))}
    end

    test "every preset resolves and round-trips through apply and detect", ctx do
      for name <- Presets.names() do
        {:ok, settings} = Presets.resolve(name)
        target = person("operator", %{people_read: true, content_read: true, self_content: true})
        assert {:ok, applied} = Presets.apply(ctx.owner, target, name)
        assert applied.role == settings.role

        grants =
          case settings.grant do
            nil -> []
            %{role: role, bits: bits} -> [struct(AccessGrant, Map.put(bits, :role, role))]
          end

        assert Presets.detect(Repo.get!(User, target.id), grants) == name
      end
    end

    test "an adjusted bit, grant or role reads as custom", ctx do
      target = person("operator")
      {:ok, updated} = Presets.apply(ctx.owner, target, :leader)
      assert Presets.detect(updated) == :leader

      adjusted = %{updated | content_read: true}
      assert Presets.detect(adjusted) == :custom
      assert Presets.detect(%{updated | role: "operator"}) == :custom
      assert Presets.detect(updated, [%AccessGrant{role: "analyst"}]) == :custom
    end

    test "unit-scoped variants are available only to unit-capable roles", ctx do
      target = person("member")

      assert {:ok, %{unit_scoped: true, role: "leader"}} =
               Presets.apply(ctx.owner, target, {:leader, unit_scoped: true})

      assert Presets.detect(Repo.get!(User, target.id)) == :leader

      assert {:error, :unit_scope_unsupported} =
               Presets.resolve({:platform_operator, unit_scoped: true})

      assert {:error, :unknown_preset} = Presets.resolve("root")
      assert {:error, :unknown_preset} = Presets.resolve(:nonexistent)

      current = Repo.get!(User, target.id)
      assert {:ok, %{unit_scoped: false}} = Presets.apply(ctx.owner, current, :member)
    end

    test "apply is audited, versioned and bumps the account", ctx do
      target = person("member")

      assert {:ok, updated} = Presets.apply(ctx.owner, target, :finance)
      assert updated.access_version == target.access_version + 1
      assert updated.export_aggregate

      assert %{metadata: %{"preset" => "finance", "user_id" => id}} =
               Repo.one!(from a in AccessAudit, where: a.action == "preset_apply")

      assert id == target.id
    end

    test "refusals: stale accounts, non-managers, owner succession, self, unheld bits", ctx do
      target = person("member")
      stale = Repo.get!(User, target.id)
      assert {:ok, _} = Presets.apply(ctx.owner, target, :analyst)
      assert {:error, :stale_version} = Presets.apply(ctx.owner, stale, :member)

      for role <- ~w(operator member project_admin analyst finance leader) do
        assert {:error, :forbidden} =
                 Presets.apply(scope(person(role)), Repo.get!(User, target.id), :member)
      end

      bare = person("security_admin")
      admin = scope(bare)
      current = Repo.get!(User, target.id)
      assert {:error, :forbidden} = Presets.apply(admin, current, :owner)
      assert {:error, :forbidden} = Presets.apply(admin, current, :security_admin)
      assert {:error, :forbidden} = Presets.apply(admin, bare, :member)
      # Leader and Finance default to disclosure this administrator does not hold.
      assert {:error, :forbidden} = Presets.apply(admin, current, :leader)
      assert {:error, :forbidden} = Presets.apply(admin, current, :finance)

      # operator holds powers a security administrator lacks; only an owner assigns it.
      assert {:error, :forbidden} =
               Presets.apply(
                 scope(person("security_admin", %{people_read: true})),
                 current,
                 :platform_operator
               )

      assert {:ok, %{role: "operator"}} = Presets.apply(ctx.owner, current, :platform_operator)

      assert {:error, :forbidden} =
               Presets.apply(ctx.owner, Repo.get!(User, target.id), "nonsense") |> normalize()
    end

    defp normalize({:error, :unknown_preset}), do: {:error, :forbidden}
    defp normalize(other), do: other

    test "the last owner cannot be demoted by a preset", ctx do
      owner_user = ctx.owner.user

      Repo.update_all(from(u in User, where: u.id != ^owner_user.id and u.role == "owner"),
        set: [role: "member"]
      )

      assert {:error, :last_owner} =
               Presets.apply(ctx.owner, Repo.get!(User, owner_user.id), :member)
    end
  end

  describe "audit log reader" do
    test "only owners and security admins read it, newest first and paged" do
      owner = person("owner")

      for n <- 1..5 do
        Repo.insert!(%AccessAudit{
          actor_type: "human",
          actor_id: owner.id,
          action: "seed_#{n}",
          resource_id: owner.id,
          outcome: "allowed",
          inserted_at: DateTime.add(DateTime.utc_now(:second), -n * 10)
        })
      end

      for role <- ~w(operator member project_admin analyst finance leader) do
        assert {:error, :forbidden} = Access.audit_log(scope(person(role)))
      end

      assert {:error, :forbidden} = Access.audit_log(nil)
      assert {:error, :forbidden} = Access.audit_log(Access.deployment_operator())

      stale = person("owner")
      assert {:ok, _} = Access.audit_log(scope(stale))

      assert {:ok, %{entries: first, next: cursor}} =
               Access.audit_log(scope(owner), limit: 3, action: nil)

      assert length(first) == 3
      assert cursor != nil
      times = Enum.map(first, & &1.at)
      assert times == Enum.sort(times, {:desc, DateTime})

      assert {:ok, %{entries: seeded, next: nil}} =
               Access.audit_log(scope(person("security_admin")), actor_id: owner.id, limit: 50)

      assert Enum.map(seeded, & &1.action) ==
               ~w(authentication_login seed_1 seed_2 seed_3 seed_4 seed_5)

      assert [%{actor: %{email: email}, target: %{email: email}, result: "allowed"} | _] = seeded
      assert email == owner.email

      assert {:ok, %{entries: rest}} = Access.audit_log(scope(owner), limit: 3, after: cursor)
      assert Enum.all?(rest, &(&1.id not in Enum.map(first, fn e -> e.id end)))
    end

    test "records the unit grant a command wrote, with the account it names" do
      units = tree()
      owner = person("owner")
      leader = person("leader")
      Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))
      {:ok, _} = Access.put_unit_grant(scope(owner), leader.id, units.root.id)

      assert {:ok, %{entries: entries}} = Access.audit_log(scope(owner), action: "unit_grant_put")
      assert [%{target: %{email: email}, metadata: %{"unit_id" => unit_id}}] = entries
      assert email == leader.email
      assert unit_id == units.root.id
    end
  end

  describe "offboarding impact" do
    test "lists keys, grants and sessions for access managers only", ctx do
      units = tree()
      owner = person("owner")
      leader = person("leader")
      Repo.update!(Ecto.Changeset.change(leader, unit_scoped: true))
      {:ok, _} = Access.put_unit_grant(scope(owner), leader.id, units.root.id)

      Repo.insert!(%AccessGrant{user_id: leader.id, project_id: ctx.project.id, role: "analyst"})

      Repo.insert!(%Key{
        name: "Leader key #{Ecto.UUID.generate()}",
        project_id: ctx.project.id,
        key_hash: :crypto.strong_rand_bytes(32),
        custody_kind: "personal",
        owner_user_id: leader.id
      })

      Repo.insert!(%UserToken{
        user_id: leader.id,
        token: :crypto.strong_rand_bytes(32),
        context: "login"
      })

      old = DateTime.add(DateTime.utc_now(:second), -365, :day)

      Repo.insert!(%UserToken{
        user_id: leader.id,
        token: :crypto.strong_rand_bytes(32),
        context: "session",
        authenticated_method: "password",
        authenticated_at: old
      })

      Repo.insert!(%UnitGrant{user_id: leader.id, org_unit_id: units.child.id, expires_at: old})

      {:ok, expired_project} =
        Execution.create_project(%{slug: "expired-grant", name: "Expired grant"})

      Repo.insert!(%AccessGrant{
        user_id: leader.id,
        project_id: expired_project.id,
        expires_at: old
      })

      assert {:ok, impact} = Access.offboarding_impact(scope(owner), leader.id)
      assert impact.user.email == leader.email
      assert [%{relation: :owner, custody_kind: "personal"}] = impact.keys
      assert [%{role: "analyst", active: true}] = impact.project_grants
      assert [%{org_unit_id: unit_id, active: true}] = impact.unit_grants
      assert unit_id == units.root.id
      assert [%{context: "session", id: session_id}] = impact.sessions
      assert session_id == leader.auth_session_id
      refute inspect(impact) =~ "key_hash"

      assert {:ok, _} = Access.offboarding_impact(scope(person("security_admin")), leader.id)

      for role <- ~w(operator member project_admin analyst finance leader) do
        assert {:error, :forbidden} = Access.offboarding_impact(scope(person(role)), leader.id)
      end

      assert {:error, :forbidden} = Access.offboarding_impact(nil, leader.id)
      assert {:error, :not_found} = Access.offboarding_impact(scope(owner), Ecto.UUID.generate())
      assert {:error, :not_found} = Access.offboarding_impact(scope(owner), "nope")
    end
  end
end
