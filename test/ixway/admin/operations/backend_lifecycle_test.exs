defmodule Ixway.Admin.Operations.BackendLifecycleTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures
  import Ixway.RoutingChangesFixtures

  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plan}
  alias Ixway.Admin.Operations.BackendLifecycle
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Connections, GatewayChanges, SettingChange}

  @topology "gateway.topology"

  setup do
    restore = install_topology!()
    on_exit(fn -> restore_topology(restore) end)
    operator = user_fixture(%{role: "operator"})

    %{
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id})
    }
  end

  defp params(lifecycle) do
    {:ok, params} = BackendLifecycle.cast(%{"backend" => "w7-local", "lifecycle" => lifecycle})
    params
  end

  test "is registered, Tier 2 and organization-wide" do
    assert {:ok, BackendLifecycle} = Operations.fetch("backend.lifecycle")
    assert BackendLifecycle.tier() == 2
    refute Operations.project_bound?("backend.lifecycle")

    assert BackendLifecycle.input_schema()["properties"]["lifecycle"]["enum"] ==
             ~w(ready draining disabled)
  end

  test "cast refuses an unknown state and extra fields" do
    assert {:error, _} = BackendLifecycle.cast(%{"backend" => "w7-local", "lifecycle" => "off"})

    assert {:error, "Pass only backend and lifecycle."} =
             BackendLifecycle.cast(%{"backend" => "w7-local", "lifecycle" => "ready", "x" => 1})

    assert {:error, _} = BackendLifecycle.cast(%{"lifecycle" => "ready"})
  end

  test "permitted? needs the role, not assurance", %{token_scope: token_scope} do
    assert BackendLifecycle.permitted?(token_scope, %{})
    assert BackendLifecycle.may_plan?(token_scope)
    finance = Access.scope(%{id: user_fixture(%{role: "finance"}).id})
    refute BackendLifecycle.may_plan?(finance)
  end

  test "describe warns that the only target of a profile goes away", %{scope: scope} do
    assert {:ok, description} = BackendLifecycle.describe(scope, params("draining"))
    assert description.label == "Drain backend"
    assert description.before == "ready"
    assert description.after == "draining"
    assert description.fence == %{"backend" => "w7-local", "lifecycle" => "ready"}
    assert description.egress == []

    [warning | _] = description.consequences
    assert warning =~ "Warning: routing profile ixway/w7-base has no ready target left"

    assert {:error, "w7-local is already ready."} =
             BackendLifecycle.describe(scope, params("ready"))

    {:ok, unknown} = BackendLifecycle.cast(%{"backend" => "w7-x", "lifecycle" => "disabled"})
    assert {:error, "No provider has the ID w7-x."} = BackendLifecycle.describe(scope, unknown)
  end

  test "apply commits through the checked writer under the lifecycle fence", %{
    scope: scope,
    token_scope: token_scope,
    operator: operator
  } do
    {:ok, %{fence: fence}} = BackendLifecycle.describe(scope, params("disabled"))
    assert {:error, :forbidden} = BackendLifecycle.apply(token_scope, params("disabled"), fence)

    {:ok, meta, _token} =
      Tokens.create(scope, %{name: "w9", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: operator.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Disable",
        tier: 2,
        operations: [%{"kind" => "backend.lifecycle"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    assert {:ok, %{summary: "w7-local is now disabled."}} =
             Commands.with_origin(%{plan_id: plan.id, token_id: meta.id}, fn ->
               BackendLifecycle.apply(scope, params("disabled"), fence)
             end)

    assert GatewayChanges.lifecycle(Connections.stored_document(), "w7-local") == "disabled"

    assert [%SettingChange{source: "mcp"}] =
             Repo.all(
               from c in SettingChange,
                 where: c.setting_key == @topology and c.plan_id == ^plan.id
             )

    # The fence was "ready"; it is disabled now.
    assert {:error, :stale_revision} = BackendLifecycle.apply(scope, params("draining"), fence)
  end
end
