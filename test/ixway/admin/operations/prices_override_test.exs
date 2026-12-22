defmodule Ixway.Admin.Operations.PricesOverrideTest do
  @moduledoc """
  `prices.override` (ADR-0281 decision 5, Tier 2): override and negotiated
  rates as a plan, through `Ixway.Pricing.Overrides`, the write path
  Settings › Model Pricing's review uses.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Operations
  alias Ixway.Admin.Operations.PricesOverride
  alias Ixway.Commands
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Pricing.{Overrides, PriceRow, Table}

  @model "prices-override-model"
  @backend "prices-override-cloud"

  setup do
    snapshot = Registry.snapshot()

    backend =
      Backend.from_config!(%{
        id: @backend,
        dialect: :openai_chat,
        base_url: "https://llm.prices-override.example.com",
        auth: :none,
        models: [@model]
      })

    :ok = Registry.put_backend(backend)
    :ok = Table.refresh()

    on_exit(fn ->
      Registry.restore(snapshot)
      Table.refresh()
    end)

    :ok
  end

  defp rate(attrs \\ %{}),
    do:
      Map.merge(
        %{
          "model" => @model,
          "meter" => "input",
          "usd_per_million" => "0.30",
          "kind" => "override",
          "source_ref" => "INV-9"
        },
        attrs
      )

  defp cast!(rates) do
    {:ok, params} = PricesOverride.cast(%{"rates" => rates})
    params
  end

  test "is a registered, organization-wide Tier 2 operation" do
    assert {:ok, PricesOverride} = Operations.fetch("prices.override")
    assert PricesOverride.tier() == 2
    refute Operations.project_bound?("prices.override")

    assert %{"required" => ["rates"], "properties" => %{"rates" => %{"maxItems" => 20}}} =
             PricesOverride.input_schema()
  end

  describe "cast/1" do
    test "normalises each rate, its number to a decimal string and backend to nil when absent" do
      assert {:ok, %{"rates" => [cast]}} =
               PricesOverride.cast(%{"rates" => [rate(%{"usd_per_million" => 1.25})]})

      assert cast == %{
               "model" => @model,
               "meter" => "input",
               "usd_per_million" => "1.25",
               "kind" => "override",
               "source_ref" => "INV-9",
               "backend" => nil
             }
    end

    test "says which rate is wrong and why" do
      assert {:error, "Rate 2: Choose override or negotiated."} =
               PricesOverride.cast(%{"rates" => [rate(), rate(%{"kind" => "catalog"})]})

      assert {:error, "Rate 1: Name where the input rate" <> _} =
               PricesOverride.cast(%{"rates" => [Map.delete(rate(), "source_ref")]})

      assert {:error, "Rate 1: pass only " <> _} =
               PricesOverride.cast(%{"rates" => [rate(%{"price" => 1})]})

      assert {:error, "Rate 1: give backend as a backend ID" <> _} =
               PricesOverride.cast(%{"rates" => [rate(%{"backend" => ""})]})

      assert {:error, "Rate 2: " <> twice} = PricesOverride.cast(%{"rates" => [rate(), rate()]})
      assert twice =~ "named twice"

      assert {:error, "Name between 1 and 20 rates."} = PricesOverride.cast(%{"rates" => []})

      assert {:error, _} =
               PricesOverride.cast(%{
                 "rates" => for(i <- 1..21, do: rate(%{"model" => "m-#{i}"}))
               })

      assert {:error, "Pass only rates."} = PricesOverride.cast(%{"rates" => [rate()], "x" => 1})
      assert {:error, _} = PricesOverride.cast(%{})
    end
  end

  test "permitted?/2 needs pricing configuration, without needing assurance" do
    for role <- ~w(owner operator finance),
        do: assert(PricesOverride.permitted?(unassured(role), %{}), role)

    for role <- ~w(member project_admin analyst leader security_admin),
        do: refute(PricesOverride.permitted?(unassured(role), %{}), role)
  end

  describe "describe/3" do
    test "an unpriced model says so before, the new rate after, and warns of the missing meter" do
      params = cast!([rate(%{"backend" => @backend})])

      assert {:ok, row} = PricesOverride.describe(scope("owner"), params)
      assert row.label == "Price override"
      assert row.target == "#{@model} input on #{@backend}"
      assert row.before == "#{@model} input on #{@backend}: unpriced"
      assert row.after == "#{@model} input on #{@backend}: $0.30 per 1M · override · #{@backend}"
      assert row.fence == %{"#{@model}|input|#{@backend}" => []}
      assert row.egress == []

      assert [effect, precedence | facts] = row.consequences
      assert effect =~ "Takes effect when the plan is approved"
      assert effect =~ "history is never rewritten"
      assert precedence == Overrides.precedence()

      assert facts == [
               "#{@model} input on #{@backend}: no output rate applies there, so a request " <>
                 "that uses output still settles UNPRICED until one is added."
             ]
    end

    test "input and output together raise no missing-meter warning" do
      params = cast!([rate(), rate(%{"meter" => "output", "usd_per_million" => "1"})])
      assert {:ok, row} = PricesOverride.describe(scope("owner"), params)
      assert row.label == "Price overrides"
      refute Enum.any?(row.consequences, &(&1 =~ "UNPRICED"))
    end

    test "names the rate it supersedes and a stronger rate that still wins" do
      owner = scope("owner")

      {:ok, _} =
        checked(owner, fn ->
          Overrides.declare(owner, [
            %{
              pattern: @model,
              usage_type: "input",
              usd_per_million: "0.50",
              provenance: "override",
              source_ref: "OLD-1"
            },
            %{
              pattern: @model,
              usage_type: "input",
              usd_per_million: "0.10",
              provenance: "negotiated",
              source_ref: "CONTRACT-1"
            }
          ])
        end)

      :ok = Table.refresh()

      assert {:ok, row} = PricesOverride.describe(owner, cast!([rate()]))
      assert row.before == "#{@model} input: $0.10 per 1M · negotiated"
      assert Enum.member?(row.consequences, "#{@model} input: replaces $0.50 per 1M · OLD-1.")

      assert Enum.any?(
               row.consequences,
               &(&1 =~
                   "A negotiated rate of $0.10 per 1M for #{@model} (any provider) still outranks it")
             )

      assert [%{"provenance" => "negotiated"}, %{"provenance" => "override"}] =
               Enum.sort_by(row.fence["#{@model}|input|"], & &1["provenance"])
    end

    test "accepts a backend an earlier provider.add in the plan adds, and refuses an unknown one" do
      params = cast!([rate(%{"backend" => "planned-cloud"})])

      assert {:error, message} = PricesOverride.describe(scope("owner"), params)
      assert message =~ "planned-cloud is not a configured provider"

      assert {:ok, provider} =
               Operations.ProviderAdd.cast(%{
                 "id" => "planned-cloud",
                 "provider" => "openai",
                 "base_url" => "https://llm.planned.example.com/v1",
                 "models" => [@model],
                 "secret" => "provider.planned-cloud"
               })

      prior = [%{"kind" => "provider.add", "params" => provider}]

      assert {:ok, row} = PricesOverride.describe(scope("owner"), params, prior)
      assert row.before == "#{@model} input on planned-cloud: unpriced"
      assert row.fence == %{"#{@model}|input|planned-cloud" => []}
    end

    test "refuses a rate an earlier prices.override in the plan already sets" do
      params = cast!([rate()])
      prior = [%{"kind" => "prices.override", "params" => params}]

      assert {:error, message} = PricesOverride.describe(scope("owner"), params, prior)
      assert message =~ "already sets #{@model} input"
    end

    test "is refused on a hosted installation" do
      hosted()
      assert {:error, message} = PricesOverride.describe(scope("owner"), cast!([rate()]))
      assert message =~ "approved pricing proposal"
    end
  end

  describe "apply/3" do
    test "declares the rates with source mcp, and resolve prices them" do
      owner = scope("owner")

      params =
        cast!([
          rate(%{"backend" => @backend}),
          rate(%{"meter" => "output", "usd_per_million" => "2"})
        ])

      {:ok, %{fence: fence}} = PricesOverride.describe(owner, params)

      assert {:ok, %{summary: summary}} =
               checked(owner, fn -> PricesOverride.apply(owner, params, fence) end)

      assert summary =~ "Declared 2 rates"
      :ok = Table.refresh()

      assert {:ok, %{usd_per_million: input}} =
               Table.resolve(@model, "input", DateTime.utc_now(), @backend)

      assert Decimal.eq?(input, Decimal.new("0.30"))
      assert Repo.aggregate(from(p in PriceRow, where: p.pattern == @model), :count) == 2
    end

    test "is stale when a rate it sets changed after the plan was described" do
      owner = scope("owner")
      params = cast!([rate()])
      {:ok, %{fence: fence}} = PricesOverride.describe(owner, params)

      {:ok, _} =
        checked(owner, fn ->
          Overrides.declare(owner, [
            %{
              pattern: @model,
              usage_type: "input",
              usd_per_million: "0.70",
              provenance: "override",
              source_ref: "PAGE"
            }
          ])
        end)

      assert {:error, message} =
               checked(owner, fn -> PricesOverride.apply(owner, params, fence) end)

      assert message =~ "changed in the price table after the plan was made"
      assert Repo.aggregate(from(p in PriceRow, where: p.pattern == @model), :count) == 1
    end

    test "is refused without fresh assurance, and writes nothing" do
      owner = scope("owner")
      params = cast!([rate()])
      {:ok, %{fence: fence}} = PricesOverride.describe(owner, params)
      unassured = %{owner | auth_session_id: nil}

      assert {:error, message} =
               checked(unassured, fn -> PricesOverride.apply(unassured, params, fence) end)

      assert message =~ "sign-in"
      refute Repo.exists?(from p in PriceRow, where: p.pattern == @model)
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

  defp scope(role), do: user_fixture(%{role: role}) |> Scope.for_user()

  defp unassured(role), do: %{scope(role) | auth_session_id: nil}

  defp checked(scope, fun), do: Commands.run(scope, fn _ -> true end, fun, fn -> :refused end)
end
