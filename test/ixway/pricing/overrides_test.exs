defmodule Ixway.Pricing.OverridesTest do
  @moduledoc """
  `Ixway.Pricing.Overrides`, the checked write path Settings › Model Pricing's
  review and a `prices.override` plan share (ADR-0281 decision 5): one
  authority check with assurance, one managed-pricing refusal, one fence and
  one change-log row per rate.
  """
  use Ixway.DataCase, async: false

  import Ixway.AccountsFixtures

  alias Ixway.Accounts.Scope
  alias Ixway.Admin.Plan
  alias Ixway.Changes.Change
  alias Ixway.Commands
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.MCP.Tokens
  alias Ixway.Pricing.{Overrides, PriceRow, Table}

  @model "overrides-test-model"

  setup do
    :ok = Table.refresh()
    on_exit(fn -> Table.refresh() end)
    :ok
  end

  defp rate(attrs \\ %{}),
    do:
      Map.merge(
        %{
          pattern: @model,
          usage_type: "input",
          usd_per_million: "0.30",
          provenance: "override",
          source_ref: "INV-1",
          backend_id: nil
        },
        attrs
      )

  describe "row/1" do
    test "normalises a rate and parses its number as a Decimal" do
      assert {:ok, row} = Overrides.row(rate(%{usd_per_million: 1.5, backend_id: "  "}))
      assert Decimal.eq?(row.usd_per_million, Decimal.new("1.5"))
      assert row.backend_id == nil
      assert {:ok, %{pattern: "claude-*"}} = Overrides.row(rate(%{pattern: " claude-* "}))
    end

    test "says why a rate is not one" do
      cases = [
        {%{pattern: ""}, "Name the model, or a prefix ending in *."},
        {%{pattern: "cl*ude"}, "cl*ude is not a model ID or a prefix ending in *."},
        {%{pattern: "claude-**"}, "claude-** is not a model ID or a prefix ending in *."},
        {%{pattern: "*"}, "Name at least the start of a model ID before the *."},
        {%{usage_type: "tokens"}, "\"tokens\" is not a meter; use one of input, output"},
        {%{usd_per_million: "-1"},
         "Give the rate in US dollars per 1M as a number, zero or more."},
        {%{usd_per_million: "cheap"}, "Give the rate in US dollars per 1M"},
        {%{provenance: "catalog"}, "Choose override or negotiated."},
        {%{source_ref: " "},
         "Name where the input rate for #{@model} came from: a contract, invoice or ticket."}
      ]

      for {attrs, sentence} <- cases do
        assert {:error, message} = Overrides.row(rate(attrs))
        assert String.starts_with?(message, sentence), "#{inspect(attrs)}: #{message}"
      end
    end

    test "a zero rate is a rate, said to be free and not unpriced" do
      assert {:ok, row} = Overrides.row(rate(%{usd_per_million: "0"}))

      assert Enum.any?(
               Overrides.consequences(row),
               &(&1 =~ "free, which is not the same as unpriced")
             )
    end
  end

  describe "declare/4" do
    test "declares each rate, closes the one it replaces and logs it" do
      scope = scope("finance")
      {:ok, [old]} = checked(scope, fn -> Overrides.declare(scope, [rate()]) end)

      assert {:ok, [new]} =
               checked(scope, fn ->
                 Overrides.declare(scope, [rate(%{usd_per_million: "0.40", source_ref: "INV-2"})])
               end)

      assert Repo.get!(PriceRow, old.id).effective_to == new.effective_from
      assert Decimal.eq?(new.usd_per_million, Decimal.new("0.40"))

      changes =
        Repo.all(from c in Change, where: c.subject_type == "price" and c.subject_id == @model)

      assert length(changes) == 2
      assert Enum.all?(changes, &(&1.source == "browser" and &1.changed_by_id == scope.user.id))
    end

    test "needs pricing configuration with fresh assurance" do
      finance = scope("finance")
      unassured = %{finance | auth_session_id: nil}

      assert {:error, :forbidden} =
               checked(unassured, fn -> Overrides.declare(unassured, [rate()]) end)

      member = scope("member")
      assert {:error, :forbidden} = checked(member, fn -> Overrides.declare(member, [rate()]) end)
      refute Repo.exists?(from p in PriceRow, where: p.pattern == @model)
    end

    test "is refused where prices change only through approved proposals" do
      hosted()
      scope = scope("owner")

      assert {:error, :managed_pricing} =
               checked(scope, fn -> Overrides.declare(scope, [rate()]) end)

      refute Repo.exists?(from p in PriceRow, where: p.pattern == @model)
    end

    test "refuses an invalid rate, an unknown backend or a rate named twice, and writes none" do
      scope = scope("owner")

      for {rows, message} <- [
            {[], "Name at least one rate."},
            {[rate(), rate(%{source_ref: ""})], "Name where the input rate"},
            {[rate(%{backend_id: "no-such-backend"})],
             "no-such-backend is not a configured provider"},
            {[rate(), rate(%{usd_per_million: "1"})], "is named twice"}
          ] do
        assert {:error, sentence} = checked(scope, fn -> Overrides.declare(scope, rows) end)
        assert sentence =~ message
      end

      refute Repo.exists?(from p in PriceRow, where: p.pattern == @model)
    end

    test "a fence taken before the rate changed refuses as stale" do
      scope = scope("owner")
      {:ok, row} = Overrides.row(rate())
      fence = Overrides.fence([row])
      assert fence == %{"#{@model}|input|" => []}

      {:ok, _} =
        checked(scope, fn -> Overrides.declare(scope, [rate(%{source_ref: "INV-0"})]) end)

      refute Overrides.fence([row]) == fence

      assert {:error, :stale_revision} =
               checked(scope, fn ->
                 Overrides.declare(scope, [rate(%{usd_per_million: "9"})], fence)
               end)

      refute Repo.exists?(from p in PriceRow, where: p.usd_per_million == ^Decimal.new("9"))

      assert {:ok, [_]} =
               checked(scope, fn ->
                 Overrides.declare(scope, [rate(%{usd_per_million: "9"})], Overrides.fence([row]))
               end)
    end

    test "inside an applied plan its change rows say mcp and name the plan" do
      owner = user_fixture(%{role: "owner"})
      scope = Scope.for_user(owner)
      plan = plan_fixture(owner)

      {:ok, _} =
        Commands.with_origin(%{plan_id: plan.id, token_id: plan.token_id}, fn ->
          checked(scope, fn -> Overrides.declare(scope, [rate()], nil, source: "mcp") end)
        end)

      change =
        Repo.one!(from c in Change, where: c.subject_type == "price" and c.subject_id == @model)

      assert change.source == "mcp"
      assert change.plan_id == plan.id
      assert change.changed_by_id == owner.id
    end

    test "Table.resolve then prices by precedence: provider scope, then negotiated over override" do
      scope = scope("owner")
      backend = registered_backend()

      {:ok, _} =
        checked(scope, fn ->
          Overrides.declare(scope, [
            rate(),
            rate(%{provenance: "negotiated", usd_per_million: "0.20"}),
            rate(%{usage_type: "output", backend_id: backend, usd_per_million: "1.10"}),
            rate(%{usage_type: "output", provenance: "negotiated", usd_per_million: "0.90"})
          ])
        end)

      :ok = Table.refresh()
      now = DateTime.utc_now()

      assert {:ok, %{usd_per_million: input, provenance: "negotiated"}} =
               Table.resolve(@model, "input", now, nil)

      assert Decimal.eq?(input, Decimal.new("0.20"))

      # Scoped to the backend beats negotiated for any provider.
      assert {:ok, %{usd_per_million: scoped, provenance: "override"}} =
               Table.resolve(@model, "output", now, backend)

      assert Decimal.eq?(scoped, Decimal.new("1.10"))

      assert {:ok, %{usd_per_million: any, provenance: "negotiated"}} =
               Table.resolve(@model, "output", now, nil)

      assert Decimal.eq?(any, Decimal.new("0.90"))
    end
  end

  describe "what a rate does" do
    test "before is the resolved rate, or unpriced; a stronger rate is named as outranking" do
      scope = scope("owner")
      {:ok, row} = Overrides.row(rate())
      assert Overrides.before_text(row) == "unpriced"
      assert Overrides.outranked_by(row) == nil

      {:ok, _} =
        checked(scope, fn ->
          Overrides.declare(scope, [rate(%{provenance: "negotiated", usd_per_million: "0.10"})])
        end)

      :ok = Table.refresh()
      assert Overrides.before_text(row) == "$0.10 per 1M · negotiated"
      assert Overrides.outranked_by(row) =~ "A negotiated rate of $0.10 per 1M for #{@model}"
      assert Overrides.replaces(row) == nil
    end
  end

  defp registered_backend do
    snapshot = Registry.snapshot()
    on_exit(fn -> Registry.restore(snapshot) end)

    backend =
      Backend.from_config!(%{
        id: "overrides-cloud",
        dialect: :openai_chat,
        base_url: "https://llm.overrides.example.com",
        auth: :none,
        models: [@model]
      })

    :ok = Registry.put_backend(backend)
    backend.id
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
      tier: 2,
      operations: [%{"kind" => "prices.override"}],
      digest: "digest",
      expires_at: DateTime.add(DateTime.utc_now(:second), 3600)
    })
  end
end
