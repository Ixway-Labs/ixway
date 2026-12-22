defmodule Ixway.Org.RoutingPolicyTest do
  @moduledoc """
  ADR-0086's precedence below the key: the principal's default, else the
  nearest active ancestor unit's.

  The precedence itself is asserted against hand-built rows — `resolve/3` is
  pure over a `Mapping` for exactly that reason — and `project/0` and
  `warm/0` are asserted against real rows in the sandbox, because a
  projection nobody ran against Postgres is a projection of nothing.

  `async: false`: `warm/0` writes a node-global ETS table.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Admin
  alias Ixway.Execution
  alias Ixway.Execution.Project
  alias Ixway.Gateway.RoutingPolicy
  alias Ixway.Org
  alias Ixway.Org.{Mapping, Membership, Principal, PrincipalIdentity, Unit}
  alias Ixway.Org.RoutingPolicy, as: Projection

  @now ~U[2026-09-07 12:00:00.000000Z]

  setup do
    RoutingPolicy.ensure_table()
    RoutingPolicy.reset()
    on_exit(&RoutingPolicy.reset/0)
    :ok
  end

  describe "warm/0 — the owner must be alive first" do
    test "refuses to project when the table's owner is not running" do
      # `RoutingPolicy.ensure_table/0` runs `:ets.new` in the calling process,
      # and `warm/0` runs inside an unlinked task. Projecting without an owner
      # would make that task the owner and take the table with it when it
      # exits — and it latches, because a restarted owner cannot tell "already
      # exists" from "I made it".
      owner = Process.whereis(RoutingPolicy)
      Process.unregister(RoutingPolicy)
      on_exit(fn -> if Process.alive?(owner), do: Process.register(owner, RoutingPolicy) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Projection.warm() == {:error, :no_owner}
        end)

      assert log =~ "routing policy warm skipped"
    end
  end

  describe "resolve/3 — the key's binding" do
    test "a key with no bound principal has no entry" do
      mapping = Mapping.new([], [], [], [])

      assert Projection.resolve(Ecto.UUID.generate(), mapping, @now) == :none
    end

    test "a retired principal contributes nothing, whatever its default says" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "ixway/auto", status: "retired")
      mapping = Mapping.new([binding(key_id, principal)], [principal], [], [])

      assert Projection.resolve(key_id, mapping, @now) == :none
    end

    test "an active principal with no default and no unit has no entry" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      mapping = Mapping.new([binding(key_id, principal)], [principal], [], [])

      assert Projection.resolve(key_id, mapping, @now) == :none
    end
  end

  describe "resolve/3 — the principal level" do
    test "a principal's own default wins over its unit's" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "ixway/frontier")
      unit = unit("/engineering", default_intent: "ixway/auto")

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, unit)],
          [unit]
        )

      assert {:ok, entry} = Projection.resolve(key_id, mapping, @now)

      assert entry == %{
               intent: "ixway/frontier",
               level: :principal,
               principal_id: principal.id,
               unit_id: nil,
               unit_path: nil,
               override: false
             }
    end

    test "a blank default reads as none and falls to the unit" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "   ")
      unit = unit("/engineering", default_intent: "ixway/auto")

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, unit)],
          [unit]
        )

      assert {:ok, %{level: :unit, intent: "ixway/auto"}} =
               Projection.resolve(key_id, mapping, @now)
    end
  end

  describe "resolve/3 — the unit level" do
    test "the unit the principal is in supplies its own default" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      unit = unit("/engineering/platform", default_intent: "ixway/auto")

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, unit)],
          [unit]
        )

      assert {:ok, entry} = Projection.resolve(key_id, mapping, @now)

      assert entry == %{
               intent: "ixway/auto",
               level: :unit,
               principal_id: principal.id,
               unit_id: unit.id,
               unit_path: "/engineering/platform",
               override: false
             }
    end

    test "a default is inherited from a grandparent" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/auto")
      engineering = unit("/acme/engineering", parent: org)
      platform = unit("/acme/engineering/platform", parent: engineering)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, platform)],
          [org, engineering, platform]
        )

      assert {:ok, %{level: :unit, intent: "ixway/auto", unit_path: "/acme"}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "the nearest ancestor wins over a farther one" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/frontier")
      engineering = unit("/acme/engineering", parent: org, default_intent: "ixway/auto")
      platform = unit("/acme/engineering/platform", parent: engineering)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, platform)],
          [org, engineering, platform]
        )

      assert {:ok, %{intent: "ixway/auto", unit_path: "/acme/engineering"}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "a retired unit in the chain is skipped and the walk continues" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/frontier")

      engineering =
        unit("/acme/engineering",
          parent: org,
          default_intent: "ixway/auto",
          status: "retired"
        )

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, engineering)],
          [org, engineering]
        )

      assert {:ok, %{intent: "ixway/frontier", unit_path: "/acme"}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "no ancestor carrying a default means no entry" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme")
      engineering = unit("/acme/engineering", parent: org)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, engineering)],
          [org, engineering]
        )

      assert Projection.resolve(key_id, mapping, @now) == :none
    end
  end

  describe "resolve/3 — which membership places the principal" do
    test "a membership not yet in force places nobody" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      unit = unit("/engineering", default_intent: "ixway/auto")

      membership =
        membership(principal, unit, valid_from: DateTime.add(@now, 3600, :second))

      mapping =
        Mapping.new([binding(key_id, principal)], [principal], [membership], [unit])

      assert Projection.resolve(key_id, mapping, @now) == :none
    end

    test "a membership that already ended places nobody" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      unit = unit("/engineering", default_intent: "ixway/auto")

      membership =
        membership(principal, unit,
          valid_from: DateTime.add(@now, -7200, :second),
          valid_until: DateTime.add(@now, -3600, :second)
        )

      mapping =
        Mapping.new([binding(key_id, principal)], [principal], [membership], [unit])

      assert Projection.resolve(key_id, mapping, @now) == :none
    end

    test "a secondary membership is ignored" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      unit = unit("/engineering", default_intent: "ixway/auto")
      membership = membership(principal, unit, primary: false)

      mapping =
        Mapping.new([binding(key_id, principal)], [principal], [membership], [unit])

      assert Projection.resolve(key_id, mapping, @now) == :none
    end
  end

  describe "resolve/3 — an override (ADR-0090)" do
    test "the highest overriding ancestor wins over a nearer override" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/frontier", override: true)

      engineering =
        unit("/acme/engineering",
          parent: org,
          default_intent: "ixway/auto",
          override: true
        )

      platform = unit("/acme/engineering/platform", parent: engineering)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, platform)],
          [org, engineering, platform]
        )

      # The *opposite* of `nearest_default/3`: a team cannot carve itself out
      # of its org's override by declaring its own.
      assert {:ok, entry} = Projection.resolve(key_id, mapping, @now)

      assert entry == %{
               intent: "ixway/frontier",
               level: :unit,
               principal_id: principal.id,
               unit_id: org.id,
               unit_path: "/acme",
               override: true
             }
    end

    test "a nearer override wins when the root declares none" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/frontier")

      engineering =
        unit("/acme/engineering",
          parent: org,
          default_intent: "ixway/auto",
          override: true
        )

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, engineering)],
          [org, engineering]
        )

      assert {:ok, %{intent: "ixway/auto", unit_path: "/acme/engineering", override: true}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "a unit override beats an overriding principal" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "ixway/frontier", override: true)
      unit = unit("/acme", default_intent: "ixway/auto", override: true)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, unit)],
          [unit]
        )

      assert {:ok, %{intent: "ixway/auto", level: :unit, override: true}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "an overriding principal wins when no ancestor overrides" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "ixway/frontier", override: true)
      unit = unit("/acme", default_intent: "ixway/auto")

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, unit)],
          [unit]
        )

      assert {:ok, entry} = Projection.resolve(key_id, mapping, @now)

      assert entry == %{
               intent: "ixway/frontier",
               level: :principal,
               principal_id: principal.id,
               unit_id: nil,
               unit_path: nil,
               override: true
             }
    end

    test "a retired overriding unit contributes nothing and the walk goes on" do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/frontier", override: true, status: "retired")
      engineering = unit("/acme/engineering", parent: org, default_intent: "ixway/auto")

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, engineering)],
          [org, engineering]
        )

      # Not the retired root's override, and not nothing either: ADR-0086's
      # nearest-default walk answers, unflagged.
      assert {:ok, %{intent: "ixway/auto", unit_path: "/acme/engineering", override: false}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "an override set on a level carrying no default is not an answer" do
      key_id = Ecto.UUID.generate()
      principal = principal(override: true)
      org = unit("/acme", default_intent: "ixway/frontier", override: true)
      engineering = unit("/acme/engineering", parent: org, override: true)

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, engineering)],
          [org, engineering]
        )

      assert {:ok, %{intent: "ixway/frontier", unit_path: "/acme", override: true}} =
               Projection.resolve(key_id, mapping, @now)
    end

    test "a blank overriding default reads as none, at both levels" do
      key_id = Ecto.UUID.generate()
      principal = principal(default_intent: "  ", override: true)
      unit = unit("/acme", default_intent: "\t", override: true)
      parent = unit

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, parent)],
          [unit]
        )

      assert Projection.resolve(key_id, mapping, @now) == :none
    end
  end

  describe "resolve/4 — the project and organization levels (ADR-0250)" do
    setup do
      key_id = Ecto.UUID.generate()
      principal = principal()
      org = unit("/acme", default_intent: "ixway/org")
      team = unit("/acme/support", parent: org)
      project = %Project{id: Ecto.UUID.generate(), default_intent: "ixway/project"}

      mapping =
        Mapping.new(
          [binding(key_id, principal)],
          [principal],
          [membership(principal, team)],
          [org, team]
        )

      %{
        key_id: key_id,
        principal: principal,
        org: org,
        team: team,
        project: project,
        mapping: mapping
      }
    end

    test "the project's default beats the organization's when no team answers", ctx do
      assert {:ok, entry} =
               Projection.resolve(ctx.key_id, ctx.mapping, @now, %{
                 project: ctx.project,
                 organization: :root
               })

      assert entry == %{
               intent: "ixway/project",
               level: :project,
               principal_id: ctx.principal.id,
               unit_id: nil,
               unit_path: nil,
               project_id: ctx.project.id,
               override: false
             }
    end

    test "a team beats its project, and without a project default the organization answers",
         ctx do
      team = %{ctx.team | default_intent: "ixway/team"}
      mapping = %{ctx.mapping | units: Map.put(ctx.mapping.units, team.id, team)}
      levels = %{project: ctx.project, organization: :root}

      assert {:ok, %{intent: "ixway/team", level: :unit}} =
               Projection.resolve(ctx.key_id, mapping, @now, levels)

      assert {:ok, %{intent: "ixway/org", level: :unit, unit_id: org_id}} =
               Projection.resolve(ctx.key_id, ctx.mapping, @now, %{
                 levels
                 | project: %{ctx.project | default_intent: nil}
               })

      assert org_id == ctx.org.id
    end

    test "a locked organization default beats the project and every team", ctx do
      org = %{ctx.org | default_intent_override: true}
      team = %{ctx.team | default_intent: "ixway/team", default_intent_override: true}
      mapping = %{ctx.mapping | units: %{org.id => org, team.id => team}}

      assert {:ok, %{intent: "ixway/org", override: true, unit_id: org_id}} =
               Projection.resolve(ctx.key_id, mapping, @now, %{
                 project: ctx.project,
                 organization: :root
               })

      assert org_id == org.id
    end

    test "a key bound to nobody still gets its project's default", ctx do
      unbound = Ecto.UUID.generate()

      assert {:ok, %{level: :project, principal_id: nil, intent: "ixway/project"}} =
               Projection.resolve(unbound, ctx.mapping, @now, %{
                 project: ctx.project,
                 organization: :root
               })

      assert Projection.resolve(unbound, ctx.mapping, @now) == :none
    end

    test "a key in another project reaches the organization through its own team", ctx do
      # Its own tree has one team and no organization of its own; the
      # organization is the default project's root, passed in.
      own_team = unit("/support-agent")
      mapping = %{ctx.mapping | units: %{own_team.id => own_team}}

      membership = membership(ctx.principal, own_team)
      mapping = %{mapping | memberships: %{ctx.principal.id => [membership]}}

      assert {:ok, %{intent: "ixway/org", unit_id: org_id}} =
               Projection.resolve(ctx.key_id, mapping, @now, %{
                 project: %{ctx.project | default_intent: nil},
                 organization: ctx.org
               })

      assert org_id == ctx.org.id
    end
  end

  describe "project/1 and warm/0 against real rows" do
    test "projects only the keys that resolve to a default" do
      {:ok, unit} = Org.create_unit(%{name: "Engineering", default_intent: "ixway/auto"})
      {with_default, _token} = create_key!()
      {without, _token} = create_key!()

      principal = key_principal!(with_default.id)

      {:ok, _membership} =
        Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

      entries = Map.new(Projection.project())

      assert %{level: :unit, intent: "ixway/auto", unit_id: projected_unit_id} =
               entries[with_default.id]

      assert projected_unit_id == unit.id
      refute Map.has_key?(entries, without.id)
    end

    test "warm/0 installs the projection into the gateway's table" do
      {:ok, unit} = Org.create_unit(%{name: "Legal", default_intent: "ixway/frontier"})
      {key, _token} = create_key!()
      principal = key_principal!(key.id)

      {:ok, _membership} =
        Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

      assert Projection.warm() == :ok

      assert {:ok, %{intent: "ixway/frontier", level: :unit, unit_path: "/legal"}} =
               RoutingPolicy.lookup(key.id)
    end

    test "a principal default beats the unit's, through the real rows" do
      {:ok, unit} = Org.create_unit(%{name: "Support", default_intent: "ixway/auto"})
      {key, _token} = create_key!()
      principal = key_principal!(key.id)

      {:ok, _membership} =
        Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

      {:ok, _updated} = Org.update_principal(principal.id, %{default_intent: "ixway/frontier"})

      assert Projection.warm() == :ok

      assert {:ok, %{intent: "ixway/frontier", level: :principal, unit_id: nil}} =
               RoutingPolicy.lookup(key.id)
    end

    test "a unit override projects through the real rows and the admin API" do
      {:ok, unit} = Org.create_unit(%{name: "Engineering Override"})
      {key, _token} = create_key!()
      principal = key_principal!(key.id)

      {:ok, _membership} =
        Org.create_membership(%{principal_id: principal.id, org_unit_id: unit.id})

      {:ok, _plain} = Org.update_unit(unit.id, %{default_intent: "ixway/auto"})
      assert Projection.warm() == :ok
      assert {:ok, %{override: false}} = RoutingPolicy.lookup(key.id)

      {:ok, _override} = Org.update_unit(unit.id, %{default_intent_override: true})
      assert Projection.warm() == :ok

      assert {:ok, %{intent: "ixway/auto", level: :unit, override: true}} =
               RoutingPolicy.lookup(key.id)
    end
  end

  describe "project/1 resolves every project's keys (ADR-0250)" do
    test "a key outside the default project gets its project's default" do
      {:ok, project} =
        Execution.create_project(%{
          slug: "policy-#{System.unique_integer([:positive])}",
          name: "P"
        })

      {:ok, project} =
        Repo.update(Ecto.Changeset.change(project, default_intent: "ixway/project"))

      {key, _token} = create_key!(%{project_id: project.id})

      assert {:ok, %{level: :project, intent: "ixway/project", project_id: project_id}} =
               Map.fetch(Map.new(Projection.project()), key.id)

      assert project_id == project.id
    end

    test "a default-project key keeps its root default below the project's" do
      {:ok, root} = Org.create_unit(%{name: "Acme Root", default_intent: "ixway/org"})
      {:ok, team} = Org.create_unit(%{name: "Support", parent_id: root.id})
      {key, _token} = create_key!()

      {:ok, _membership} =
        Org.create_membership(%{principal_id: key_principal!(key.id).id, org_unit_id: team.id})

      assert %{level: :unit, intent: "ixway/org"} = Map.new(Projection.project())[key.id]

      Repo.update!(
        Ecto.Changeset.change(Repo.get!(Project, Project.default_id()),
          default_intent: "ixway/project"
        )
      )

      assert %{level: :project, intent: "ixway/project"} = Map.new(Projection.project())[key.id]
    end
  end

  ## Fixtures

  defp principal(opts \\ []) do
    %Principal{
      id: Ecto.UUID.generate(),
      kind: "human",
      display_name: "Someone",
      status: Keyword.get(opts, :status, "active"),
      default_intent: Keyword.get(opts, :default_intent),
      default_intent_override: Keyword.get(opts, :override, false)
    }
  end

  defp unit(path, opts \\ []) do
    parent = Keyword.get(opts, :parent)

    %Unit{
      id: Ecto.UUID.generate(),
      parent_id: parent && parent.id,
      kind: "team",
      name: path |> String.split("/") |> List.last(),
      path: path,
      status: Keyword.get(opts, :status, "active"),
      default_intent: Keyword.get(opts, :default_intent),
      default_intent_override: Keyword.get(opts, :override, false)
    }
  end

  defp binding(key_id, principal) do
    %PrincipalIdentity{
      id: Ecto.UUID.generate(),
      principal_id: principal.id,
      kind: "virtual_key",
      value: key_id,
      source: "key_default",
      valid_from: DateTime.add(@now, -86_400, :second)
    }
  end

  defp membership(principal, unit, opts \\ []) do
    %Membership{
      id: Ecto.UUID.generate(),
      principal_id: principal.id,
      org_unit_id: unit.id,
      primary: Keyword.get(opts, :primary, true),
      valid_from: Keyword.get(opts, :valid_from, DateTime.add(@now, -86_400, :second)),
      valid_until: Keyword.get(opts, :valid_until)
    }
  end

  defp create_key!(attrs \\ %{}) do
    attrs = Map.put(attrs, :name, "policy-key-#{System.unique_integer([:positive])}")
    # `Admin.create_key/1`, not `Keys.create_key/1`: the binding to a
    # principal is what makes a key resolve to a policy at all, and the mint
    # is where it is made.
    {:ok, key, token} = Admin.create_key(attrs)
    {key, token}
  end

  # The boot seed binds every key to its own principal; `Keys.create_key/1`
  # does the same on mint, so this reads the binding rather than making one.
  defp key_principal!(key_id) do
    identity =
      Repo.one!(
        from i in PrincipalIdentity, where: i.kind == "virtual_key" and i.value == ^key_id
      )

    Repo.get!(Principal, identity.principal_id)
  end
end
