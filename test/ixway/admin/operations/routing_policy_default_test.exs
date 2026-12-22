defmodule Ixway.Admin.Operations.RoutingPolicyDefaultTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.{Access, Changes, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.RoutingPolicyDefault
  alias Ixway.Execution.Project
  alias Ixway.Org.Unit

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    operator = user_fixture(%{role: "operator"})
    {:ok, root} = Org.create_unit(%{name: "Acme"})
    {:ok, team} = Org.create_unit(%{name: "W7 Team", parent_id: root.id})

    %{
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id}),
      root: root,
      team: team
    }
  end

  defp params(args) do
    {:ok, params} = RoutingPolicyDefault.cast(args)
    params
  end

  test "kind, tier and a closed input schema" do
    assert RoutingPolicyDefault.kind() == "routing.policy.default"
    assert RoutingPolicyDefault.tier() == 2
    assert %{"additionalProperties" => false} = RoutingPolicyDefault.input_schema()
  end

  test "cast normalises levels and refuses what cannot be set" do
    assert {:ok, %{"level" => "team", "name" => "W7 Team", "profile" => nil, "locked" => false}} =
             RoutingPolicyDefault.cast(%{
               "level" => "unit",
               "name" => "W7 Team",
               "profile" => nil
             })

    id = Ecto.UUID.generate()

    assert {:ok, %{"level" => "project", "project_id" => ^id}} =
             RoutingPolicyDefault.cast(%{"level" => "project", "id" => id, "profile" => "x"})

    assert {:error, _} = RoutingPolicyDefault.cast(%{"level" => "key", "profile" => "x"})
    assert {:error, _} = RoutingPolicyDefault.cast(%{"level" => "team", "name" => "W7 Team"})

    assert {:error, "A project default cannot be enforced."} =
             RoutingPolicyDefault.cast(%{
               "level" => "project",
               "id" => id,
               "profile" => "x",
               "locked" => true
             })

    assert {:error, _} =
             RoutingPolicyDefault.cast(%{"level" => "organization", "id" => id, "profile" => "x"})

    assert {:error, _} =
             RoutingPolicyDefault.cast(%{
               "level" => "team",
               "name" => "a",
               "profile" => "x",
               "z" => 1
             })
  end

  test "permitted? needs gateway configuration", %{token_scope: token_scope} do
    params = params(%{"level" => "organization", "profile" => "ixway/w7-base"})
    assert RoutingPolicyDefault.permitted?(token_scope, params)
    finance = user_fixture(%{role: "finance"})
    refute RoutingPolicyDefault.permitted?(Access.scope(%{id: finance.id}), params)
  end

  test "describe names who inherits and fences on the row", %{
    token_scope: token_scope,
    team: team
  } do
    assert {:ok, description} =
             RoutingPolicyDefault.describe(
               token_scope,
               params(%{
                 "level" => "team",
                 "name" => "W7 Team",
                 "profile" => "ixway/w7-base",
                 "locked" => true
               })
             )

    assert description.target == "Unit W7 Team"
    assert description.before == "inherits"
    assert description.after == "ixway/w7-base · locked"
    assert description.fence == %{"id" => team.id, "default" => nil, "locked" => false}
    text = Enum.join(description.consequences, " ")
    assert text =~ "primary unit is this one"
    assert text =~ "Locked: it beats every default below it"
    assert text =~ "Active keys beneath it: 0"
  end

  test "describe refuses an unknown profile, an unchanged default and a missing row", %{
    token_scope: token_scope
  } do
    assert {:error, "No routing profile is named ixway/typo."} =
             RoutingPolicyDefault.describe(
               token_scope,
               params(%{"level" => "organization", "profile" => "ixway/typo"})
             )

    assert {:error, "That default is already set."} =
             RoutingPolicyDefault.describe(
               token_scope,
               params(%{"level" => "organization", "profile" => nil})
             )

    assert {:error, message} =
             RoutingPolicyDefault.describe(
               token_scope,
               params(%{"level" => "team", "name" => "Nobody", "profile" => "ixway/w7-base"})
             )

    assert message =~ "no team named Nobody"
  end

  test "describe/3 accepts a profile an earlier operation of the plan creates", %{
    token_scope: token_scope
  } do
    params = params(%{"level" => "organization", "profile" => "ixway/w7-planned"})
    assert {:error, _} = RoutingPolicyDefault.describe(token_scope, params, [])

    prior = [
      %{
        "kind" => "routing.profile.put",
        "params" => %{
          "name" => "ixway/w7-planned",
          "targets" => [%{"backend" => "w7-local", "model" => "fast"}]
        }
      }
    ]

    assert {:ok, _} = RoutingPolicyDefault.describe(token_scope, params, prior)
  end

  test "apply writes through the page's path and refuses a moved default", %{
    scope: scope,
    token_scope: token_scope,
    root: root
  } do
    params = params(%{"level" => "organization", "profile" => "ixway/w7-base"})
    {:ok, %{fence: fence}} = RoutingPolicyDefault.describe(token_scope, params)

    assert {:error, :forbidden} = RoutingPolicyDefault.apply(token_scope, params, fence)

    assert {:ok, %{summary: "Organization Acme now defaults to ixway/w7-base."}} =
             RoutingPolicyDefault.apply(scope, params, fence)

    assert Repo.get!(Unit, root.id).default_intent == "ixway/w7-base"
    assert [_change] = Changes.for_subject("routing_policy", root.id)

    assert {:error, message} = RoutingPolicyDefault.apply(scope, params, fence)
    assert message =~ "changed since"
  end

  test "a project default by slug", %{scope: scope, token_scope: token_scope} do
    project = Repo.get!(Project, Project.default_id())

    params = params(%{"level" => "project", "name" => project.slug, "profile" => "ixway/w7-base"})
    {:ok, %{fence: fence} = description} = RoutingPolicyDefault.describe(token_scope, params)
    assert Enum.join(description.consequences, " ") =~ "cannot be enforced"
    assert {:ok, _} = RoutingPolicyDefault.apply(scope, params, fence)
    assert Repo.get!(Project, project.id).default_intent == "ixway/w7-base"
  end
end
