defmodule Ixway.Operator.RoutingChangesTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.{Access, Changes, Commands, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plan
  alias Ixway.Changes.Change
  alias Ixway.Execution.Project
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Connections, GatewayEditor, RoutingChanges, SettingChange}
  alias Ixway.Org.Unit

  @topology "gateway.topology"

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    operator = user_fixture(%{role: "operator"})

    %{
      operator: operator,
      scope: Scope.for_user(operator),
      unassured: Access.scope(%{id: operator.id})
    }
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w7", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Routing",
        tier: 2,
        operations: [%{"kind" => "routing.profile.put"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end

  defp saved(name), do: RoutingChanges.saved_profile(Connections.stored_document(), name)

  describe "delete_profile/3" do
    test "deletes only the reviewed profile and logs the change", %{scope: scope} do
      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))

      assert {:ok, _} =
               RoutingChanges.put_profile(scope, nil, profile("ixway/keep", ["slow"]), nil)

      assert {:ok, _} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
      refute saved("ixway/w7-base")
      assert saved("ixway/keep")

      changes =
        Repo.all(
          from c in SettingChange,
            where: c.setting_key == @topology and c.changed_by_id == ^scope.user.id
        )

      assert Enum.any?(changes, fn change ->
               old = get_in(change.old_value, ["value", "intents"]) || []
               new = get_in(change.new_value, ["value", "intents"]) || []

               Enum.any?(old, &(&1["name"] == "ixway/w7-base")) and
                 not Enum.any?(new, &(&1["name"] == "ixway/w7-base"))
             end)
    end

    test "retains explicit key allowlists instead of broadening access", %{scope: scope} do
      {:ok, key, _token} =
        Ixway.Admin.create_key(%{name: "restricted", allowed_intents: ["ixway/w7-base"]})

      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))
      assert {:ok, _} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
      assert Repo.get!(Ixway.Gateway.Key, key.id).allowed_intents == ["ixway/w7-base"]
    end

    test "an active key default blocks deletion but a revoked key does not", %{scope: scope} do
      {:ok, key, _token} =
        Ixway.Admin.create_key(%{name: "key-default", default_intent: "ixway/w7-base"})

      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))
      assert {:error, message} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
      assert message =~ "routing default"
      Repo.update!(Ecto.Changeset.change(key, status: "revoked"))
      assert {:ok, _} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
    end

    test "refuses a changed, missing or unfenced profile", %{scope: scope} do
      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))

      assert {:ok, _} =
               RoutingChanges.put_profile(
                 scope,
                 "ixway/w7-base",
                 profile("ixway/w7-base", ["slow"]),
                 revision
               )

      assert {:error, :stale_revision} =
               RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)

      assert {:error, :stale_revision} =
               RoutingChanges.delete_profile(scope, "ixway/w7-base", nil)

      assert {:error, _} = RoutingChanges.delete_profile(scope, "ixway/missing", revision)
      assert saved("ixway/w7-base")
    end

    test "rechecks authority and assurance", %{scope: scope, unassured: unassured} do
      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))

      assert {:error, :forbidden} =
               RoutingChanges.delete_profile(unassured, "ixway/w7-base", revision)

      Repo.update!(Ecto.Changeset.change(scope.user, role: "analyst"))

      assert {:error, :forbidden} =
               RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)

      assert saved("ixway/w7-base")
    end

    test "refuses a default added after review until it is cleared", %{scope: scope} do
      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))
      {:ok, unit} = Org.create_unit(%{name: "Delete guard"})
      unit = Repo.update!(Ecto.Changeset.change(unit, default_intent: "ixway/w7-base"))
      assert {:error, message} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
      assert message =~ "Reassign or clear"
      assert saved("ixway/w7-base")
      Repo.update!(Ecto.Changeset.change(unit, default_intent: nil))
      assert {:ok, _} = RoutingChanges.delete_profile(scope, "ixway/w7-base", revision)
    end
  end

  describe "put_profile/4" do
    test "creates a profile once; a taken name is refused", %{scope: scope} do
      profile = profile("ixway/w7-new", ["fast", "slow"])
      assert {:ok, _} = RoutingChanges.put_profile(scope, nil, profile, nil)
      assert saved("ixway/w7-new")["targets"] == profile["targets"]

      assert {:error, message} = RoutingChanges.put_profile(scope, nil, profile, nil)
      assert message =~ "already exists"
    end

    test "fences on the profile's own revision", %{scope: scope} do
      revision = GatewayEditor.profile_revision(saved("ixway/w7-base"))
      changed = profile("ixway/w7-base", ["slow", "fast"])

      # An edit elsewhere in the document does not conflict.
      assert {:ok, _} =
               RoutingChanges.put_profile(scope, nil, profile("ixway/w7-other", ["fast"]), nil)

      assert {:ok, _} = RoutingChanges.put_profile(scope, "ixway/w7-base", changed, revision)

      assert {:error, :stale_revision} =
               RoutingChanges.put_profile(scope, "ixway/w7-base", changed, revision)
    end

    test "needs current authority with assurance", %{unassured: unassured} do
      assert {:error, :forbidden} =
               RoutingChanges.put_profile(unassured, nil, profile("ixway/w7-x", ["fast"]), nil)

      analyst = Scope.for_user(user_fixture(%{role: "analyst"}))

      assert {:error, :forbidden} =
               RoutingChanges.put_profile(analyst, nil, profile("ixway/w7-x", ["fast"]), nil)

      refute saved("ixway/w7-x")
    end

    test "refuses unserved, unknown and unclassified models in sentences", %{scope: scope} do
      assert {:error, message} =
               RoutingChanges.put_profile(scope, nil, profile("ixway/w7-x", ["missing"]), nil)

      assert message =~ "w7-local / missing: its provider does not serve it"

      ghost = %{
        profile("ixway/w7-x", ["fast"])
        | "targets" => [%{"backend" => "w7-ghost", "model" => "fast"}]
      }

      assert {:error, message} = RoutingChanges.put_profile(scope, nil, ghost, nil)
      assert message =~ "w7-ghost / fast: its connection no longer exists"

      frontier = Map.put(profile("ixway/w7-x", ["fast"]), "capability", "frontier")
      assert {:error, message} = RoutingChanges.put_profile(scope, nil, frontier, nil)
      assert message =~ "below this profile's Frontier minimum"
      refute saved("ixway/w7-x")
    end

    test "inside a plan, the setting history is marked mcp", %{scope: scope, operator: operator} do
      origin = plan_origin(operator)

      Commands.with_origin(origin, fn ->
        assert {:ok, _} =
                 RoutingChanges.put_profile(scope, nil, profile("ixway/w7-plan", ["fast"]), nil)
      end)

      assert %SettingChange{source: "mcp", changed_by_id: changed_by} =
               Repo.one(
                 from c in SettingChange,
                   where: c.setting_key == @topology and c.plan_id == ^origin.plan_id
               )

      assert changed_by == operator.id
    end
  end

  test "profile_review/2 states what moves" do
    saved = profile("ixway/w7-base", ["fast"])
    draft = %{profile("ixway/w7-base", ["slow", "fast"]) | "mode" => "enforce"}
    review = RoutingChanges.profile_review(saved, draft)

    assert review.before =~ "Mode Shadow"
    assert review.after =~ "Mode Enforced"
    text = Enum.join(review.consequences, " ")
    assert text =~ "go to w7-local / slow first"
    assert text =~ "Enforced: requests go where the strategy sends them."

    assert RoutingChanges.profile_text(draft) =~
             "Declared order · Enforced · pin on · minimum Standard · models: 1. w7-local / slow, 2. w7-local / fast"
  end

  describe "set_policy_default/6" do
    setup do
      {:ok, root} = Org.create_unit(%{name: "Acme"})
      {:ok, team} = Org.create_unit(%{name: "W7 Team", parent_id: root.id})
      %{root: root, team: team}
    end

    test "sets a team default and logs it in the change log", %{scope: scope, team: team} do
      before = RoutingChanges.policy_state("team", team)

      assert {:ok, %Unit{default_intent: "ixway/w7-base", default_intent_override: true}} =
               RoutingChanges.set_policy_default(scope, "team", team.id, "ixway/w7-base", before,
                 locked: true
               )

      assert [%Change{} = change] = Changes.for_subject("routing_policy", team.id)
      assert change.action == "updated"
      assert change.source == "browser"
      assert change.changed_by_id == scope.user.id
      assert change.after["default_intent"] == "ixway/w7-base"
      assert change.after["default_intent_override"] == true
      assert change.after["level"] == "team"
      assert change.before["default_intent"] == nil
    end

    test "inside a plan, the change is marked mcp with the plan id", %{
      scope: scope,
      root: root,
      operator: operator
    } do
      origin = plan_origin(operator)

      Commands.with_origin(origin, fn ->
        assert {:ok, _} =
                 RoutingChanges.set_policy_default(
                   scope,
                   "organization",
                   root.id,
                   "ixway/w7-base",
                   %{"default" => nil, "locked" => false}
                 )
      end)

      assert [%Change{source: "mcp", plan_id: plan_id} = change] =
               Changes.for_subject("routing_policy", root.id)

      assert plan_id == origin.plan_id
      assert change.after["level"] == "organization"
    end

    test "refuses a stale default, an unknown profile and a scope without assurance", %{
      scope: scope,
      unassured: unassured,
      team: team
    } do
      before = RoutingChanges.policy_state("team", team)

      assert {:error, message} =
               RoutingChanges.set_policy_default(scope, "team", team.id, "ixway/typo", before)

      assert message =~ "No routing profile is named ixway/typo"

      assert {:error, :forbidden} =
               RoutingChanges.set_policy_default(
                 unassured,
                 "team",
                 team.id,
                 "ixway/w7-base",
                 before
               )

      {:ok, _} = Org.update_unit(team.id, %{default_intent: "ixway/w7-base"})

      assert {:error, message} =
               RoutingChanges.set_policy_default(scope, "team", team.id, nil, before)

      assert message =~ "changed since"
      assert Changes.for_subject("routing_policy", team.id) == []
    end

    test "accepts a profile the stored topology holds before the registry reloads", %{
      scope: scope,
      team: team
    } do
      Repo.transact(fn ->
        assert {:ok, _} =
                 RoutingChanges.put_profile(scope, nil, profile("ixway/w7-fresh", ["fast"]), nil)

        assert {:ok, %Unit{default_intent: "ixway/w7-fresh"}} =
                 RoutingChanges.set_policy_default(
                   scope,
                   "team",
                   team.id,
                   "ixway/w7-fresh",
                   RoutingChanges.policy_state("team", team)
                 )

        project = Repo.get!(Project, Project.default_id())

        assert {:ok, %Project{default_intent: "ixway/w7-fresh"}} =
                 RoutingChanges.set_policy_default(
                   scope,
                   "project",
                   project.id,
                   "ixway/w7-fresh",
                   RoutingChanges.policy_state("project", project)
                 )

        {:ok, :done}
      end)
    end

    test "a project default writes the project's own change log", %{scope: scope} do
      project = Repo.get!(Project, Project.default_id())
      before = RoutingChanges.policy_state("project", project)

      assert {:ok, %Project{default_intent: "ixway/w7-base"}} =
               RoutingChanges.set_policy_default(
                 scope,
                 "project",
                 project.id,
                 "ixway/w7-base",
                 before
               )

      assert Enum.any?(
               Changes.for_subject("project", project.id),
               &(&1.after["default_intent"] == "ixway/w7-base")
             )
    end

    test "the admin API's path logs a person's default too", %{scope: scope} do
      {:ok, principal} = Org.create_principal(%{kind: "human", display_name: "W7 Person"})

      assert {:ok, _} =
               Org.update_principal(scope, principal.id, %{default_intent: "ixway/w7-base"})

      assert [%Change{} = change] = Changes.for_subject("routing_policy", principal.id)
      assert change.after == %{"default_intent" => "ixway/w7-base", "level" => "person"}

      # A change that touches no routing field logs nothing more.
      assert {:ok, _} = Org.update_principal(scope, principal.id, %{display_name: "Renamed"})
      assert length(Changes.for_subject("routing_policy", principal.id)) == 1
    end
  end

  test "policy_reach/3 counts keys beneath a level" do
    {:ok, root} = Org.create_unit(%{name: "Acme", default_intent: "ixway/w7-base"})
    {:ok, _key, _token} = Ixway.Admin.create_key(%{name: "w7-key"})

    assert RoutingChanges.policy_reach("organization", root.id) =~ ~r/Active keys beneath it: \d+/
  end
end
