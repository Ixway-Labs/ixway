defmodule Ixway.Admin.Operations.RoutingProfileDeleteTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.{Access, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.{RoutingProfileDelete, RoutingProfilePut}
  alias Ixway.Execution.Project
  alias Ixway.Operator.{Connections, RoutingChanges}

  @name "ixway/w7-base"

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    operator = user_fixture(%{role: "operator"})

    %{
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id})
    }
  end

  defp params(args) do
    {:ok, params} = RoutingProfileDelete.cast(args)
    params
  end

  defp saved(name), do: RoutingChanges.saved_profile(Connections.stored_document(), name)

  test "kind, tier, a closed schema and registration" do
    assert RoutingProfileDelete.kind() == "routing.profile.delete"
    assert RoutingProfileDelete.tier() == 2
    assert %{"additionalProperties" => false} = RoutingProfileDelete.input_schema()
    assert {:ok, RoutingProfileDelete} = Operations.fetch("routing.profile.delete")
  end

  test "cast refuses unknown arguments and a missing name" do
    assert {:ok, %{"name" => @name}} = RoutingProfileDelete.cast(%{"name" => @name})
    assert {:error, _} = RoutingProfileDelete.cast(%{"name" => @name, "force" => true})
    assert {:error, _} = RoutingProfileDelete.cast(%{})
    assert {:error, _} = RoutingProfileDelete.cast(%{"name" => ""})
  end

  test "permitted? follows the gateway configuration role", %{token_scope: token_scope} do
    assert RoutingProfileDelete.permitted?(token_scope, params(%{"name" => @name}))
    finance = user_fixture(%{role: "finance"})
    refute RoutingProfileDelete.permitted?(Access.scope(%{id: finance.id}), %{"name" => @name})
  end

  test "an ordinary profile is described and deleted at its revision", %{
    scope: scope,
    token_scope: token_scope
  } do
    revision = RoutingChanges.profile_fence(Connections.stored_document(), @name)

    assert {:ok, description} =
             RoutingProfileDelete.describe(token_scope, params(%{"name" => @name}))

    assert description.label == "Delete routing profile"
    assert description.before == RoutingChanges.profile_text(saved(@name))
    assert description.before =~ "w7-local / fast"
    assert description.fence == %{"profile" => @name, "revision" => revision}
    text = Enum.join(description.consequences, " ")
    assert text =~ "Requests naming #{@name} will be refused"
    assert text =~ "Active keys that may name #{@name} as their model now: "
    assert text =~ "change.restore"
    assert text =~ "routing.profile.put"

    params = params(%{"name" => @name})

    assert {:error, :forbidden} =
             RoutingProfileDelete.apply(token_scope, params, description.fence)

    assert {:ok, %{summary: summary}} =
             RoutingProfileDelete.apply(scope, params, description.fence)

    assert summary =~ "Deleted routing profile #{@name}"
    refute saved(@name)
  end

  test "an unknown name is refused", %{token_scope: token_scope} do
    assert {:error, "There is no routing profile named ixway/nope."} =
             RoutingProfileDelete.describe(token_scope, params(%{"name" => "ixway/nope"}))
  end

  test "a subscription pool is refused and pointed at subscription.pool.delete" do
    document = %{"intents" => [%{"name" => "ixway/pool", "subscription_pool" => %{}}]}

    assert {:error, message} =
             RoutingProfileDelete.topology(document, %{"name" => "ixway/pool"})

    assert message =~ "subscription.pool.delete"
  end

  test "a profile a default names is refused, naming each default", %{
    scope: scope,
    token_scope: token_scope
  } do
    {:ok, root} = Org.create_unit(%{name: "Acme"})
    {:ok, _} = Org.update_unit(root.id, %{default_intent: @name})

    from(p in Project, where: p.id == ^Project.default_id())
    |> Repo.update_all(set: [default_intent: @name])

    project = Repo.get!(Project, Project.default_id())

    assert {:error, message} =
             RoutingProfileDelete.describe(token_scope, params(%{"name" => @name}))

    assert message =~ "Acme"
    assert message =~ "Project #{project.name}"
    assert message =~ "routing.policy.default"

    # The write refuses on its own, for a plan described before the default was set.
    revision = RoutingChanges.profile_fence(Connections.stored_document(), @name)
    fence = %{"profile" => @name, "revision" => revision}
    assert {:error, _} = RoutingProfileDelete.apply(scope, params(%{"name" => @name}), fence)
    assert saved(@name)
  end

  test "a stale revision is refused", %{scope: scope, token_scope: token_scope} do
    {:ok, %{fence: fence}} =
      RoutingProfileDelete.describe(token_scope, params(%{"name" => @name}))

    revision = RoutingChanges.profile_fence(Connections.stored_document(), @name)

    {:ok, _} =
      RoutingChanges.put_profile(scope, @name, profile(@name, ["fast", "slow"]), revision)

    assert {:error, :stale_revision} =
             RoutingProfileDelete.apply(scope, params(%{"name" => @name}), fence)

    assert saved(@name)
  end

  test "a later routing.profile.put in the same plan sees the profile gone", %{
    token_scope: token_scope
  } do
    prior = [%{"kind" => "routing.profile.delete", "params" => params(%{"name" => @name})}]
    refute RoutingChanges.saved_profile(Operations.planned_topology(prior), @name)

    {:ok, change} = RoutingProfilePut.cast(%{"name" => @name, "mode" => "enforce"})

    assert {:error, message} = RoutingProfilePut.describe(token_scope, change, prior)
    assert message =~ "new routing profile"

    {:ok, create} = RoutingProfilePut.cast(%{"name" => @name, "targets" => ["w7-local/slow"]})
    assert {:ok, description} = RoutingProfilePut.describe(token_scope, create, prior)
    assert description.label == "Create routing profile"
    assert description.fence == %{"profile" => @name, "revision" => RoutingChanges.absent()}

    # A second delete of the same profile in the plan is refused.
    assert {:error, "There is no routing profile named " <> _} =
             RoutingProfileDelete.describe(token_scope, params(%{"name" => @name}), prior)
  end
end
