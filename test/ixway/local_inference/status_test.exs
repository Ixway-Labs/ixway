defmodule Ixway.LocalInference.StatusTest do
  use Ixway.DataCase, async: false
  import Ixway.AccountsFixtures
  alias Ixway.Accounts.Scope
  alias Ixway.Gateway.Qualification.Authority
  alias Ixway.LocalInference.{Control, Resource, Status}
  alias IxwayWeb.Configure.LocalQualificationChange

  setup do
    Ixway.GlobalState.isolate()
    %{scope: Scope.for_user(user_fixture(%{role: "owner"}))}
  end

  test "resource snapshots and milestones are withheld from delegated viewers", %{scope: scope} do
    assert Status.latest(nil) == %{}
    assert Status.milestones(nil) == %{}
    member = Scope.for_user(user_fixture(%{role: "member"}))
    assert Status.latest(member) == %{}
    assert Status.milestones(member) == %{}
    assert Status.milestones(scope) == %{}
    assert Status.latest(scope) == %{}
  end

  test "only local models add optional setup state and stale UI authority is refreshed", %{
    scope: scope
  } do
    original = Application.get_env(:ixway, Ixway.Gateway)

    local = %{
      id: "status-local",
      engine: :ollama,
      dialect: :openai_chat,
      base_url: "http://127.0.0.1:1",
      auth: :none,
      models: ["tiny"]
    }

    cloud = %{local | id: "status-cloud", engine: :cloud}
    Application.put_env(:ixway, Ixway.Gateway, backends: [local, cloud], aliases: [], intents: [])
    Ixway.Gateway.Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Ixway.Gateway.Registry.reload()
    end)

    assert %{window_days: 7, rows: [], qualified_grants: 0} = Status.milestones(scope)
    assert Map.keys(Status.latest(scope)) == [{"status-local", "tiny"}]

    component = IxwayWeb.ProviderManagerComponent

    row = %{
      key: "selected",
      backend: "status-local",
      model: "tiny",
      self_hosted: true,
      can_inspect_local: true,
      local_deployment: nil,
      local_workflow: %{admitted: true}
    }

    socket =
      Phoenix.Component.assign(%Phoenix.LiveView.Socket{},
        revision: component.revision(),
        rows: [row],
        selected: "selected",
        current_scope: scope,
        local_status_at: System.monotonic_time(:millisecond) - 60_000
      )

    assert {:ok, refreshed} = component.update(%{}, socket)
    assert [%{local_workflow: %{admitted: false}}] = refreshed.assigns.rows
  end

  test "review fences deployment membership and current owner before reserving", %{scope: scope} do
    key = "resource:status-fixture-#{System.unique_integer([:positive])}"

    fields = %{
      "resource_key" => key,
      "direct_work" => "shared",
      "capacity" => 1,
      "proof_ref" => "fixture:shared",
      "cancellation" => "retain_uncertain"
    }

    change = LocalQualificationChange.change(:resource, %{fields: fields}, {nil, "obsolete"})
    assert {:error, :deployment_changed} = LocalQualificationChange.commit(scope, change)
    change = %{change | revision: {nil, Resource.membership(key)}}
    assert {:error, :forbidden} = LocalQualificationChange.commit(nil, change)
    assert {:ok, resource} = LocalQualificationChange.commit(scope, change)
    assert resource.state == "closed"
    assert {:error, :physical_resource_unavailable} = Authority.resource(key)
    assert {:error, :invalid_resource} = Control.reserve_resource(scope, %{"resource_key" => key})
  end
end
