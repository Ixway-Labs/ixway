defmodule Ixway.Admin.Operations.PricesSeedTest do
  @moduledoc """
  `prices.seed` (ADR-0281 decision 5): Refresh provider pricing as a pricing
  change, never maintenance. The plan shows the dry run's counts, fences on
  them, and queues the same operation Settings › Model Pricing's review queues.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations.PricesSeed
  alias Ixway.Admin.Plan
  alias Ixway.Changes.Change
  alias Ixway.Commands
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.MCP.Tokens
  alias Ixway.Operator.{Operation, Operations}
  alias Ixway.Pricing.Refresh

  setup do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)
    :ok
  end

  test "cast/1 takes no arguments" do
    assert {:ok, %{}} = PricesSeed.cast(%{})
    assert {:error, _} = PricesSeed.cast(%{"providers" => ["openai"]})
  end

  test "input_schema/0 admits no properties" do
    assert %{"additionalProperties" => false, "properties" => props} = PricesSeed.input_schema()
    assert props == %{}
  end

  test "permitted?/2 needs pricing configuration, not maintenance, without needing assurance" do
    for role <- ~w(owner operator finance),
        do: assert(PricesSeed.permitted?(unassured(role), %{}), role)

    for role <- ~w(member project_admin analyst leader security_admin),
        do: refute(PricesSeed.permitted?(unassured(role), %{}), role)
  end

  describe "describe/2" do
    test "states the dry run's counts and the review dialog's consequences" do
      {:ok, preview} = Refresh.preview()

      assert {:ok, row} = PricesSeed.describe(owner_scope(), %{})
      assert row.label == "Refresh provider pricing"
      assert row.after == "adds #{preview["inserted"]} rates, closes #{preview["closed"]}"
      assert row.consequences == Refresh.consequences(preview)
      assert row.fence == Refresh.fence(preview)
      assert is_binary(row.fence)
    end

    test "is refused on a hosted installation" do
      hosted()
      assert {:error, message} = PricesSeed.describe(owner_scope(), %{})
      assert message =~ "approved pricing proposal"
    end
  end

  describe "apply/3" do
    test "queues the refresh with source mcp" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      plan = plan_fixture(owner)

      assert {:ok, %{summary: "Price refresh queued"}} =
               Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
                 checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
               end)

      operation = Repo.one!(from o in Operation, where: o.kind == "pricing_seed")
      assert operation.status == "queued"
      assert operation.params["source"] == "mcp"
      assert operation.params["dry_run"] == false
    end

    test "the queued seed's change-log row links to the applied plan that queued it" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      plan = plan_fixture(owner)

      {:ok, _} =
        Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
          checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
        end)

      operation = Repo.one!(from o in Operation, where: o.kind == "pricing_seed")
      assert operation.params["plan_id"] == plan.id
      assert operation.params["plan_token_id"] == plan.token_id

      applied(plan, owner)
      assert :ok = Operations.perform(operation.id)
      assert Repo.get!(Operation, operation.id).status == "succeeded"

      change = Repo.one!(from c in Change, where: c.subject_type == "price_seed")
      assert change.plan_id == plan.id
      assert change.source == "mcp"
      assert change.changed_by_id == owner.id
    end

    test "a seed whose plan cannot be confirmed fails rather than claim the plan" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      plan = plan_fixture(owner)

      {:ok, _} =
        Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
          checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
        end)

      operation = Repo.one!(from o in Operation, where: o.kind == "pricing_seed")

      # Still proposed: never applied, so nothing may be attributed to it.
      assert :ok = Operations.perform(operation.id)
      failed = Repo.get!(Operation, operation.id)
      assert failed.status == "failed"
      assert failed.error_code == "origin_invalid"
      refute Repo.exists?(from c in Change, where: c.subject_type == "price_seed")
    end

    test "a page's seed carries no plan, and the job ignores none" do
      scope = owner_scope()
      {:ok, operation} = Refresh.request(scope, "settings_live")
      refute Map.has_key?(operation.params, "plan_id")
      assert :ok = Operations.perform(operation.id)

      change = Repo.one!(from c in Change, where: c.subject_type == "price_seed")
      assert change.plan_id == nil
      assert change.source == "settings_live"
    end

    test "a finance account may queue it" do
      scope = user_fixture(%{role: "finance"}) |> Scope.for_user()
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      assert {:ok, _} = checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
    end

    test "is refused without fresh assurance, and nothing is queued" do
      owner = user_fixture(%{role: "owner"})
      {:ok, %{fence: fence}} = PricesSeed.describe(Scope.for_user(owner), %{})
      token_scope = %{Scope.for_user(owner) | auth_session_id: nil}

      assert {:error, message} =
               checked(token_scope, fn -> PricesSeed.apply(token_scope, %{}, fence) end)

      assert message =~ "sign-in"
      refute Repo.exists?(from o in Operation, where: o.kind == "pricing_seed")
    end

    test "is refused for a role without pricing configuration" do
      scope = user_fixture(%{role: "member"}) |> Scope.for_user()
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      assert {:error, _} = checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
    end

    test "is refused when the catalogue's effect moved after the plan was described" do
      scope = owner_scope()
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})

      backend =
        Backend.from_config!(%{
          id: "plan-prices-openai",
          dialect: :openai_chat,
          base_url: "https://api.openai.com",
          auth: :none,
          models: ["gpt-4o", "gpt-4o-mini"]
        })

      # A new backend whose catalogue provider prices its models: the dry
      # run now adds rates it did not before.
      :ok = Registry.put_backend(%{backend | provider: :openai})

      {:ok, %{fence: moved}} = PricesSeed.describe(scope, %{})
      assert moved != fence

      assert {:error, message} = checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
      assert message =~ "changed after this plan was made"
      refute Repo.exists?(from o in Operation, where: o.kind == "pricing_seed")
    end

    test "is refused on a hosted installation" do
      scope = owner_scope()
      {:ok, %{fence: fence}} = PricesSeed.describe(scope, %{})
      hosted()

      assert {:error, message} = checked(scope, fn -> PricesSeed.apply(scope, %{}, fence) end)
      assert message =~ "approved pricing proposal"
    end
  end

  defp hosted do
    previous = Application.get_env(:ixway, Ixway.Billing.Authority)
    Application.put_env(:ixway, Ixway.Billing.Authority, mode: :hosted)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ixway, Ixway.Billing.Authority, previous),
        else: Application.delete_env(:ixway, Ixway.Billing.Authority)
    end)
  end

  defp applied(plan, user) do
    plan
    |> Ecto.Changeset.change(
      status: "applied",
      decided_by_id: user.id,
      decided_at: DateTime.utc_now(:second)
    )
    |> Repo.update!()
  end

  defp owner_scope, do: user_fixture(%{role: "owner"}) |> Scope.for_user()

  defp unassured(role),
    do: %{Scope.for_user(user_fixture(%{role: role})) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)

  defp plan_fixture(user) do
    {:ok, token, _plaintext} =
      Tokens.create(Scope.for_user(user), %{
        name: "plan",
        scopes: ["self:read"],
        all_projects: true
      })

    Repo.insert!(%Plan{
      user_id: user.id,
      token_id: token.id,
      token_revision: token.revision,
      title: "test plan",
      tier: 1,
      operations: [%{"kind" => "prices.seed"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
