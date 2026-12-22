defmodule Ixway.Admin.RoutingPlanTest do
  @moduledoc """
  One plan carrying dependent topology and routing operations: a provider,
  models enabled on it, a profile over them and an organization default
  naming that profile. Every operation is described before any applies, so
  the later ones describe against the topology the earlier ones will leave
  (`Ixway.Admin.Operation`'s `describe/3` and `topology/2`), and approval
  applies all of them in one transaction, each fenced on its own object.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Changes, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.{Operations, Plans}
  alias Ixway.Gateway.Registry
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Operator.{Connections, GatewayChanges, RoutingChanges, SecretsCache, SettingChange}
  alias Ixway.Operator.{Secrets, SettingsCache}
  alias Ixway.Org.Unit

  @topology "gateway.topology"
  @secret "provider.w7-plan-openai"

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

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-w7-plan"})
    {:ok, root} = Org.create_unit(%{name: "Acme"})
    user = user_fixture(%{role: "operator"})
    scope = Scope.for_user(user)

    {:ok, token, _plaintext} =
      Tokens.create(scope, %{name: "Harness", scopes: ["self:read"], all_projects: true})

    # `admin:plan` is not a scope a token can be minted with yet, so the
    # grant is built as the MCP transport would build it.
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

    %{scope: scope, context: context, root: root}
  end

  defp provider_args,
    do: %{
      "id" => "w7-openai",
      "provider" => "openai",
      "base_url" => "https://llm.w7.example.com/v1",
      "models" => ["gpt-4"],
      "class" => "standard",
      "secret" => @secret
    }

  # A catalogue model the new provider could enable, read from the topology
  # the provider.add would leave: nothing is written yet.
  defp candidate do
    {:ok, params} = Operations.ProviderAdd.cast(provider_args())
    document = Operations.planned_topology([%{"kind" => "provider.add", "params" => params}])
    {:ok, [model | _]} = GatewayChanges.enable_candidates(document, "w7-openai")
    model
  end

  defp operations(model) do
    [
      %{"kind" => "provider.add", "args" => provider_args()},
      %{
        "kind" => "models.enable",
        "args" => %{"backend" => "w7-openai", "models" => [model], "class" => "standard"}
      },
      %{
        "kind" => "routing.profile.put",
        "args" => %{
          "name" => "ixway/w7-plan",
          "targets" => ["w7-openai/gpt-4", "w7-openai/" <> model],
          "fallbacks" => %{"capacity" => "w7-openai/" <> model}
        }
      },
      %{
        "kind" => "routing.policy.default",
        "args" => %{"level" => "organization", "profile" => "ixway/w7-plan"}
      }
    ]
  end

  test "dependent operations describe at proposal and apply together", ctx do
    model = candidate()

    # Alone, the profile cannot be described: its provider does not exist yet.
    assert {:error, message} =
             Plans.propose(ctx.context, "Profile alone", [Enum.at(operations(model), 2)])

    assert message =~ "Operation 1 (routing.profile.put)"

    assert {:ok, plan} = Plans.propose(ctx.context, "Route through w7", operations(model))
    assert plan.tier == 2

    assert [provider, models, profile, default] = plan.operations
    assert provider["description"]["fence"] == %{"id_free" => "w7-openai"}
    assert Map.keys(models["description"]["fence"]) == [model]

    assert profile["description"]["fence"] == %{
             "profile" => "ixway/w7-plan",
             "revision" => "absent"
           }

    assert profile["description"]["after"] =~ "1. w7-openai / gpt-4, 2. w7-openai / #{model}"
    assert default["description"]["fence"]["default"] == nil

    # Nothing is written at proposal.
    assert Connections.stored_document()["backends"] in [nil, []]
    assert Plans.check(ctx.scope, plan) == :current

    assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
    assert applied.status == "applied"
    assert length(applied.outcome["results"]) == 4

    document = Connections.stored_document()
    assert [%{"id" => "w7-openai", "models" => served}] = document["backends"]
    assert model in served

    assert %{"targets" => [_, _], "fallbacks" => %{"capacity" => %{"model" => ^model}}} =
             RoutingChanges.saved_profile(document, "ixway/w7-plan")

    assert Repo.get!(Unit, ctx.root.id).default_intent == "ixway/w7-plan"

    topology_changes =
      Repo.all(
        from c in SettingChange,
          where: c.setting_key == @topology and c.plan_id == ^plan.id
      )

    assert length(topology_changes) == 3
    assert Enum.all?(topology_changes, &(&1.source == "mcp"))

    assert [%{source: "mcp", plan_id: plan_id}] =
             Changes.for_subject("routing_policy", ctx.root.id)

    assert plan_id == plan.id
  end

  test "a later operation that cannot apply rolls back the earlier ones", ctx do
    model = candidate()
    assert {:ok, plan} = Plans.propose(ctx.context, "Route through w7", operations(model))

    # The default changes after planning: the plan has drifted and writes nothing.
    {:ok, _} = Org.update_unit(ctx.root.id, %{default_intent: "ixway/elsewhere"})

    assert {:error, :stale} = Plans.approve(ctx.scope, plan.id, plan.digest)
    assert Connections.stored_document()["backends"] in [nil, []]
    refute RoutingChanges.saved_profile(Connections.stored_document(), "ixway/w7-plan")
  end
end
