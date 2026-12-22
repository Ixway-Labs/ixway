defmodule Ixway.Admin.Operations.ModelsEnableTest do
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Commands}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.ModelsEnable
  alias Ixway.Admin.Plan
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Connections, GatewayChanges, SettingChange, SettingsCache}

  @topology "gateway.topology"

  setup do
    gateway = Application.get_env(:ixway, Ixway.Gateway)
    Application.put_env(:ixway, Ixway.Gateway, backends: [], aliases: [], baseline: nil)
    SettingsCache.delete(@topology)
    Registry.reload()

    on_exit(fn ->
      SettingsCache.delete(@topology)
      Application.put_env(:ixway, Ixway.Gateway, gateway)
      Registry.reload()
    end)

    {:ok, _} =
      Connections.add_provider(
        %{
          "id" => "w4-models",
          "provider" => "openai",
          "engine" => "cloud",
          "models" => "gpt-4",
          "auth" => "client_passthrough"
        },
        nil
      )

    {:ok, candidates} =
      GatewayChanges.enable_candidates(Connections.stored_document(), "w4-models")

    operator = user_fixture(%{role: "operator"})

    %{
      operator: operator,
      scope: Scope.for_user(operator),
      token_scope: Access.scope(%{id: operator.id}),
      models: Enum.take(candidates, 2)
    }
  end

  defp params(models) do
    {:ok, params} = ModelsEnable.cast(%{"backend" => "w4-models", "models" => models})
    params
  end

  test "kind, tier and a closed input schema" do
    assert ModelsEnable.kind() == "models.enable"
    assert ModelsEnable.tier() == 1
    assert %{"additionalProperties" => false} = ModelsEnable.input_schema()
  end

  test "cast refuses wildcards, empty lists and extra fields" do
    assert {:error, _} = ModelsEnable.cast(%{"backend" => "w4-models", "models" => []})
    assert {:error, _} = ModelsEnable.cast(%{"backend" => "w4-models", "models" => ["gpt-*"]})

    assert {:error, _} =
             ModelsEnable.cast(%{"backend" => "w4-models", "models" => ["a"], "x" => 1})

    assert {:ok, %{"models" => ["a", "b"]}} =
             ModelsEnable.cast(%{"backend" => "w4-models", "models" => ["b", "a", "b"]})
  end

  test "permitted? follows the gateway configuration role", %{token_scope: token_scope} do
    assert ModelsEnable.permitted?(token_scope, params(["x"]))
    finance = user_fixture(%{role: "finance"})
    refute ModelsEnable.permitted?(Access.scope(%{id: finance.id}), params(["x"]))
  end

  test "describe pins each model's review revision", %{token_scope: token_scope, models: models} do
    assert {:ok, description} = ModelsEnable.describe(token_scope, params(models))
    assert description.before =~ "off"
    assert description.after =~ "on"
    assert description.egress == []
    assert Map.keys(description.fence) == Enum.sort(models)

    assert description.consequences == [
             "Clients can request this model here. It joins a routing profile only when you add it."
           ]
  end

  test "describe refuses an unknown model and one already enabled", %{token_scope: token_scope} do
    assert {:error, message} = ModelsEnable.describe(token_scope, params(["no-such-w4-model"]))
    assert message =~ "catalogue"
    assert {:error, message} = ModelsEnable.describe(token_scope, params(["gpt-4"]))
    assert message =~ "already enabled"
  end

  test "apply enables the models in one revision marked mcp under the plan", %{
    operator: operator,
    scope: scope,
    token_scope: token_scope,
    models: models
  } do
    {:ok, %{fence: fence}} = ModelsEnable.describe(token_scope, params(models))
    origin = plan_origin(operator)

    assert {:ok, %{summary: summary}} =
             Commands.with_origin(origin, fn ->
               ModelsEnable.apply(scope, params(models), fence)
             end)

    assert summary =~ "w4-models"
    served = hd(Connections.stored_document()["backends"])["models"]
    assert Enum.all?(models, &(&1 in served))

    assert [%SettingChange{source: "mcp"}] =
             Repo.all(from c in SettingChange, where: c.plan_id == ^origin.plan_id)
  end

  test "apply is refused without assurance and when a model's state moved", %{
    scope: scope,
    token_scope: token_scope,
    models: [model | _]
  } do
    {:ok, %{fence: fence}} = ModelsEnable.describe(token_scope, params([model]))
    assert {:error, :forbidden} = ModelsEnable.apply(token_scope, params([model]), fence)

    # Someone declares a class for the model after planning.
    document = Connections.stored_document()
    revision = GatewayChanges.model_review_revision(document, "w4-models", model)

    {:ok, _} =
      GatewayChanges.save_model_change(scope, "w4-models", model, %{"class" => "light"}, revision)

    assert {:error, :stale_revision} = ModelsEnable.apply(scope, params([model]), fence)
    refute model in hd(Connections.stored_document()["backends"])["models"]
  end

  defp plan_origin(user) do
    {:ok, meta, _token} =
      Tokens.create(Scope.for_user(user), %{name: "w4", scopes: ["self:read"], all_projects: true})

    plan =
      Repo.insert!(%Plan{
        user_id: user.id,
        token_id: meta.id,
        token_revision: meta.revision,
        title: "Enable models",
        tier: 1,
        operations: [%{"kind" => "models.enable"}],
        digest: "digest",
        expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
      })

    %{plan_id: plan.id, token_id: meta.id}
  end
end
