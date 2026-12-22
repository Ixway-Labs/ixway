defmodule Ixway.Admin.FreshInstallPlanTest do
  @moduledoc """
  Plans a harness makes against a fresh install, where the objects later
  steps name do not exist until earlier steps of the same plan create them:
  the organization root (no unit tree yet), a project made by
  `project.create`, and a provider whose catalogue a price refresh should
  count. Each proposes and approves through `Ixway.Admin.Plans`, so every
  step is described before any applies and all apply in one transaction.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.{Access, Admin, Changes, Commands, Org}
  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.{PlannedProject, RoutingPolicyDefault}
  alias Ixway.Admin.Plans
  alias Ixway.Execution.Project
  alias Ixway.Gateway.{Key, Registry}
  alias Ixway.MCP.{Context, Grant, Tokens}
  alias Ixway.Operator.{Operation, Operations, RoutingChanges, Secrets, SecretsCache}
  alias Ixway.Operator.SettingsCache
  alias Ixway.Org.{PrincipalIdentity, RoutingPolicy, Unit}
  alias Ixway.Pricing.{PriceRow, Refresh, Table}

  @topology "gateway.topology"
  @secret "provider.fresh-plan-openai"
  @profile "ixway/fresh-plan"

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

    {:ok, _} = Secrets.put(%{name: @secret, purpose: "provider", credential: "sk-fresh-plan"})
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

    # A fresh install: the default project has no unit tree.
    refute Repo.exists?(from u in Unit, where: u.project_id == ^Project.default_id())
    %{user: user, scope: scope, context: context, grant: grant}
  end

  defp provider,
    do: %{
      "kind" => "provider.add",
      "args" => %{
        "id" => "fresh-openai",
        "provider" => "openai",
        "base_url" => "https://llm.fresh.example.com/v1",
        "models" => ["gpt-4"],
        "class" => "standard",
        "secret" => @secret
      }
    }

  defp profile,
    do: %{
      "kind" => "routing.profile.put",
      "args" => %{"name" => @profile, "targets" => ["fresh-openai/gpt-4"]}
    }

  describe "an organization default on a fresh install" do
    test "creates the organization root, sets its default, and keys placed under it resolve to it",
         ctx do
      default = %{
        "kind" => "routing.policy.default",
        "args" => %{"level" => "organization", "profile" => @profile}
      }

      assert {:ok, plan} =
               Plans.propose(ctx.context, "Route everyone", [provider(), profile(), default])

      assert [_, _, %{"description" => description}] = plan.operations

      assert description["target"] == "Organization Organization"

      assert description["fence"] == %{
               "organization" => "absent",
               "default" => nil,
               "locked" => false
             }

      assert hd(description["consequences"]) == RoutingChanges.organization_creation()
      assert hd(description["consequences"]) =~ "reaches no key until people are placed in units"

      # Nothing is written at proposal.
      assert RoutingChanges.organization() == :absent

      assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
      assert applied.status == "applied"

      assert {:ok, %Unit{} = root} = RoutingChanges.organization()
      assert root.kind == "org" and root.parent_id == nil
      assert root.default_intent == @profile
      assert root.project_id == Project.default_id()

      # Both the root's creation and its default are in the change log, linked to the plan.
      changes = Changes.for_subject("routing_policy", root.id)
      assert Enum.sort(Enum.map(changes, & &1.action)) == ["created", "updated"]
      assert Enum.all?(changes, &(&1.plan_id == plan.id and &1.source == "mcp"))

      # A key whose person sits in the organization's tree now resolves to
      # the default, by the rule the gateway's lookup uses.
      {:ok, key, _token} = Admin.create_key(%{name: "fresh-org-key"})
      principal = key_principal!(key.id)
      {:ok, _} = Org.create_membership(%{principal_id: principal.id, org_unit_id: root.id})

      assert %{intent: @profile, unit_id: unit_id} = Map.new(RoutingPolicy.project())[key.id]
      assert unit_id == root.id
      assert {:ok, %{result: {:profile, @profile}}} = RoutingPolicy.explain(key.id)
    end

    test "a root created after the plan was described makes it stale, and nothing is written",
         ctx do
      default = %{
        "kind" => "routing.policy.default",
        "args" => %{"level" => "organization", "profile" => @profile}
      }

      assert {:ok, plan} =
               Plans.propose(ctx.context, "Route everyone", [provider(), profile(), default])

      {:ok, _} = Org.create_unit(%{name: "Acme", kind: "org"})

      assert {:error, :stale} = Plans.approve(ctx.scope, plan.id, plan.digest)
      assert [%Unit{name: "Acme", default_intent: nil}] = Repo.all(Unit)
    end

    test "a forest names no organization and is refused", ctx do
      {:ok, _} = Org.create_unit(%{name: "One"})
      {:ok, _} = Org.create_unit(%{name: "Two"})

      assert {:error, message} =
               Plans.propose(ctx.context, "Route everyone", [
                 provider(),
                 profile(),
                 %{
                   "kind" => "routing.policy.default",
                   "args" => %{"level" => "organization", "profile" => @profile}
                 }
               ])

      assert message =~ "several roots"
    end

    test "creating the root needs assurance", ctx do
      unassured = %{ctx.scope | auth_session_id: nil}
      assert {:error, _} = RoutingChanges.create_organization(unassured)
      assert RoutingChanges.organization() == :absent
    end
  end

  describe "steps naming a project created earlier in the plan" do
    test "project, default and key propose and approve in one go; the key is revealed", ctx do
      operations = [
        provider(),
        profile(),
        %{"kind" => "project.create", "args" => %{"name" => "E2E", "slug" => "e2e"}},
        %{
          "kind" => "routing.policy.default",
          "args" => %{"level" => "project", "name" => "e2e", "profile" => @profile}
        },
        %{
          "kind" => "key.create",
          "args" => %{
            "name" => "e2e-key",
            "project" => "e2e",
            "budget_usd" => 10,
            "expires_in_days" => 14
          }
        },
        %{
          "kind" => "harness.bundle.create",
          "args" => %{
            "name" => "e2e-harness",
            "project" => "e2e",
            "dialect" => "anthropic",
            "login" => "client",
            "budget_usd" => 5,
            "expires_in_days" => 7
          }
        }
      ]

      assert {:ok, plan} = Plans.propose(ctx.context, "Set up e2e", operations)
      assert [_, _, _, default, key, bundle] = plan.operations

      assert default["description"]["fence"] == %{
               "created_in_plan" => "e2e",
               "default" => nil,
               "locked" => false
             }

      assert hd(default["description"]["consequences"]) =~ "created earlier in this plan"
      assert %{"created_in_plan" => "e2e", "name_free" => true} = key["description"]["fence"]
      assert key["description"]["after"] =~ "project E2E"
      assert hd(key["description"]["consequences"]) =~ "created earlier in this plan"
      assert %{"created_in_plan" => "e2e", "names_free" => true} = bundle["description"]["fence"]
      refute Repo.get_by(Project, slug: "e2e")

      assert {:ok, applied, reveals} =
               Plans.approve(ctx.scope, plan.id, plan.digest, public_url: "https://ixway.test")

      assert applied.status == "applied"
      project = Repo.get_by!(Project, slug: "e2e")
      assert project.default_intent == @profile

      key = Repo.get_by!(Key, name: "e2e-key")
      assert key.project_id == project.id
      assert key.raw_capture == true
      assert Repo.get_by!(Key, name: "e2e-harness-model").project_id == project.id

      assert [
               %{label: "Inference key e2e-key", value: "ixk_" <> _},
               %{label: "Harness bundle e2e-harness"}
             ] =
               reveals

      # The key takes the project's default, set by the same plan.
      assert {:ok, %{result: {:profile, @profile}}} = RoutingPolicy.explain(key.id)
    end

    test "a step naming a project no earlier step creates is still refused", ctx do
      assert {:error, message} =
               Plans.propose(ctx.context, "Key only", [
                 %{
                   "kind" => "key.create",
                   "args" => %{
                     "name" => "orphan",
                     "project" => "e2e",
                     "budget_usd" => 10,
                     "expires_in_days" => 14
                   }
                 }
               ])

      assert message =~ "No active project matches e2e"
    end

    test "adding models to a project the plan creates says it already allows any model", ctx do
      assert {:error, message} =
               Plans.propose(ctx.context, "Models", [
                 provider(),
                 %{"kind" => "project.create", "args" => %{"name" => "E2E", "slug" => "e2e"}},
                 %{
                   "kind" => "project.models.add",
                   "args" => %{"project" => "e2e", "models" => ["fresh-openai/gpt-4"]}
                 }
               ])

      assert message =~ "Project e2e allows any model"
    end

    test "a project someone else created is never written as if this plan created it", ctx do
      {:ok, project} = Ixway.Execution.create_project(%{name: "E2E", slug: "e2e"})
      fence = %{"created_in_plan" => "e2e", "default" => nil, "locked" => false}
      params = %{"level" => "project", "name" => "e2e", "profile" => nil, "locked" => false}

      # Outside a plan, and inside a plan that did not create it.
      assert {:error, message} = RoutingPolicyDefault.apply(ctx.scope, params, fence)
      assert message =~ "was not created by this plan"

      Commands.with_origin(%{plan_id: Ecto.UUID.generate(), token_id: ctx.grant.token_id}, fn ->
        refute PlannedProject.created_here?(project)
      end)
    end

    test "a narrowed token still cannot name a project that does not exist", ctx do
      narrowed = %{ctx.context | grant: %{ctx.grant | project_ids: [Project.default_id()]}}

      assert {:error, message} =
               Plans.propose(narrowed, "Set up e2e", [
                 %{"kind" => "project.create", "args" => %{"name" => "E2E", "slug" => "e2e"}}
               ])

      assert message =~ "limited to some projects"
    end
  end

  describe "a price refresh after a provider added earlier in the plan" do
    test "previews the new provider's catalogue and seeds it after apply", ctx do
      priced_provider = put_in(provider(), ["args", "models"], ["gpt-4.1"])
      {:ok, alone} = Refresh.preview()

      assert {:ok, plan} =
               Plans.propose(ctx.context, "Connect and price", [
                 priced_provider,
                 %{"kind" => "prices.seed", "args" => %{}}
               ])

      assert [_, %{"description" => description}] = plan.operations
      assert %{"topology" => "planned", "preview" => digest} = description["fence"]
      assert is_binary(digest)
      [_, inserted] = Regex.run(~r/adds (\d+) rates/, description["after"])
      assert String.to_integer(inserted) > alone["inserted"]
      assert List.last(description["consequences"]) =~ "earlier operations of this plan"

      assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
      assert applied.status == "applied"

      operation = Repo.one!(from o in Operation, where: o.kind == "pricing_seed")
      assert operation.status == "queued"
      assert operation.params["plan_id"] == plan.id

      # The registry reloads when the topology commits; the queued refresh
      # then prices the new backend's catalogue models.
      assert Enum.any?(Registry.backends(), &(&1.id == "fresh-openai"))
      assert :ok = Operations.perform(operation.id)
      assert Repo.get!(Operation, operation.id).status == "succeeded"

      assert Repo.exists?(
               from r in PriceRow,
                 where:
                   r.backend_id == "fresh-openai" and r.pattern == "gpt-4.1" and
                     r.usage_type == "input"
             )
    end

    test "without a topology change in the plan, the fence stays the plain digest", ctx do
      assert {:ok, plan} =
               Plans.propose(ctx.context, "Price", [%{"kind" => "prices.seed", "args" => %{}}])

      {:ok, preview} = Refresh.preview()
      assert [%{"description" => %{"fence" => fence}}] = plan.operations
      assert fence == Refresh.fence(preview)
    end
  end

  describe "price overrides for a provider added earlier in the plan" do
    @unpriced "fresh-unpriced-model"

    defp unpriced_provider,
      do: put_in(provider(), ["args", "models"], [@unpriced])

    defp override(meter, usd),
      do: %{
        "model" => @unpriced,
        "meter" => meter,
        "usd_per_million" => usd,
        "backend" => "fresh-openai",
        "kind" => "override",
        "source_ref" => "provider pricing page"
      }

    test "a model the catalogue leaves unpriced is priced once the plan is approved", ctx do
      now = DateTime.utc_now()
      assert Table.resolve(@unpriced, "input", now, "fresh-openai") == :unpriced

      assert {:ok, plan} =
               Plans.propose(ctx.context, "Connect and price", [
                 unpriced_provider(),
                 %{
                   "kind" => "prices.override",
                   "args" => %{"rates" => [override("input", "0.30"), override("output", 1.2)]}
                 }
               ])

      assert plan.tier == 2
      assert [_, %{"description" => description}] = plan.operations

      assert description["before"] ==
               "#{@unpriced} input on fresh-openai: unpriced; " <>
                 "#{@unpriced} output on fresh-openai: unpriced"

      refute Enum.any?(description["consequences"], &(&1 =~ "UNPRICED"))
      refute Repo.exists?(from r in PriceRow, where: r.pattern == @unpriced)

      assert {:ok, applied, []} = Plans.approve(ctx.scope, plan.id, plan.digest)
      assert applied.status == "applied"

      :ok = Table.refresh()
      now = DateTime.utc_now()

      assert {:ok, %{usd_per_million: input, provenance: "override"}} =
               Table.resolve(@unpriced, "input", now, "fresh-openai")

      assert {:ok, %{usd_per_million: output}} =
               Table.resolve(@unpriced, "output", now, "fresh-openai")

      assert Decimal.eq?(input, Decimal.new("0.30"))
      assert Decimal.eq?(output, Decimal.new("1.2"))

      changes = Changes.for_subject("price", @unpriced)
      assert length(changes) == 2
      assert Enum.all?(changes, &(&1.plan_id == plan.id and &1.source == "mcp"))
    end

    test "a backend neither configured nor added earlier in the plan is refused", ctx do
      assert {:error, message} =
               Plans.propose(ctx.context, "Price", [
                 %{"kind" => "prices.override", "args" => %{"rates" => [override("input", 1)]}}
               ])

      assert message =~ "fresh-openai is not a configured provider"
    end
  end

  defp key_principal!(key_id) do
    identity =
      Repo.one!(
        from i in PrincipalIdentity, where: i.kind == "virtual_key" and i.value == ^key_id
      )

    Repo.get!(Ixway.Org.Principal, identity.principal_id)
  end
end
