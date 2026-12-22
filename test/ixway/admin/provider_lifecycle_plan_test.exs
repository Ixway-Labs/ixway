defmodule Ixway.Admin.ProviderLifecyclePlanTest do
  @moduledoc """
  Plans carrying the provider lifecycle operations: a base-URL change and a
  drain of another backend applied together, and a provider added and then
  edited in the same plan, where the edit is described against the
  topology the addition will leave (`describe/3`, `topology/2`) and fenced
  on the backend object the addition writes.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plans
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Operator.{Connections, GatewayChanges, Secrets, SecretsCache, SettingChange}
  alias Ixway.Operator.SettingsCache

  @topology "gateway.topology"
  @secret "provider.w9-plan-openai"

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      SecretsCache.delete(@secret)
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
    end)

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w9-plan"})
    user = user_fixture(%{role: "operator"})
    scope = Scope.for_user(user)

    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    grant = %Grant{
      token_id: token.id,
      user_id: user.id,
      name: token.name,
      scopes: MapSet.new([:admin_plan]),
      project_ids: :all,
      revision: token.revision,
      expires_at: token.expires_at
    }

    context = %Context{
      scope: Access.scope(%{id: user.id}),
      grant: grant,
      now: DateTime.utc_now(),
      correlation_id: Ecto.UUID.generate(),
      client: %{"name" => "test-harness", "version" => "1"}
    }

    %{scope: scope, context: context}
  end

  defp connect(id, url) do
    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => id,
          "provider" => "openai",
          "engine" => "cloud",
          "base_url" => url,
          "models" => "gpt-4",
          "auth" => "secret",
          "secret" => @secret,
          "auth_scheme" => "recommended"
        },
        nil
      )
  end

  defp plan_changes(plan_id),
    do:
      Repo.all(
        from c in SettingChange, where: c.setting_key == @topology and c.plan_id == ^plan_id
      )

  test "a base-URL change and a drain of another backend apply together", ctx do
    connect("w9-a", "https://a.w9.example.com/v1")
    connect("w9-b", "https://b.w9.example.com/v1")

    operations = [
      %{
        "kind" => "provider.update",
        "args" => %{"id" => "w9-a", "base_url" => "https://a2.w9.example.com/v1"}
      },
      %{
        "kind" => "backend.lifecycle",
        "args" => %{"backend" => "w9-b", "lifecycle" => "draining"}
      }
    ]

    assert {:ok, plan} = Plans.propose(ctx.context, "Move a, drain b", operations)
    assert plan.tier == 2
    assert [update, drain] = plan.operations
    assert update["description"]["egress"] == ["a2.w9.example.com"]
    assert drain["description"]["fence"] == %{"backend" => "w9-b", "lifecycle" => "ready"}

    # Nothing is written at proposal.
    assert GatewayChanges.lifecycle(Connections.stored_document(), "w9-b") == "ready"

    assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
    assert applied.status == "applied"

    document = Connections.stored_document()
    assert GatewayChanges.backend(document, "w9-a")["base_url"] == "https://a2.w9.example.com/v1"
    assert GatewayChanges.lifecycle(document, "w9-b") == "draining"

    changes = plan_changes(plan.id)
    assert length(changes) == 2
    assert Enum.all?(changes, &(&1.source == "mcp"))
  end

  test "a provider added and edited in one plan", ctx do
    operations = [
      %{
        "kind" => "provider.add",
        "args" => %{
          "id" => "w9-new",
          "provider" => "openai",
          "base_url" => "https://first.w9.example.com/v1",
          "models" => ["gpt-4"],
          "secret" => @secret
        }
      },
      %{
        "kind" => "provider.update",
        "args" => %{"id" => "w9-new", "base_url" => "https://second.w9.example.com/v1"}
      },
      %{
        "kind" => "backend.lifecycle",
        "args" => %{"backend" => "w9-new", "lifecycle" => "draining"}
      }
    ]

    # Alone, the edit cannot be described: the provider does not exist yet.
    assert {:error, message} = Plans.propose(ctx.context, "Edit alone", [Enum.at(operations, 1)])
    assert message =~ "No provider has the ID w9-new"

    assert {:ok, plan} = Plans.propose(ctx.context, "Add then edit", operations)
    assert [_add, update, drain] = plan.operations
    assert update["description"]["before"] == "w9-new → https://first.w9.example.com/v1"
    assert update["description"]["after"] == "w9-new → https://second.w9.example.com/v1"
    assert drain["description"]["before"] == "ready"
    assert Connections.stored_document()["backends"] in [nil, []]

    assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
    assert applied.status == "applied"

    assert [%{"id" => "w9-new", "base_url" => "https://second.w9.example.com/v1"} = backend] =
             Connections.stored_document()["backends"]

    assert backend["lifecycle"] == "draining"
    assert length(plan_changes(plan.id)) == 3
  end

  test "an edit to the backend after planning makes the plan stale", ctx do
    connect("w9-a", "https://a.w9.example.com/v1")

    operations = [
      %{"kind" => "provider.update", "args" => %{"id" => "w9-a", "label" => "Alpha"}}
    ]

    assert {:ok, plan} = Plans.propose(ctx.context, "Relabel", operations)

    {:ok, _} =
      GatewayChanges.update_provider(
        ctx.scope,
        "w9-a",
        %{"label" => "Other"},
        GatewayChanges.backend_revision(Connections.stored_document(), "w9-a"),
        mode: :page
      )

    assert {:error, :stale} = Plans.approve(ctx.scope, plan.id, plan.digest)
    assert GatewayChanges.backend(Connections.stored_document(), "w9-a")["label"] == "Other"
  end
end
