defmodule Ixway.Billing.GovernanceTest do
  use Ixway.DataCase, async: false
  import Ixway.BillingFixtures
  alias Ixway.Billing.{Authority, Governance, Projector, Terms}
  alias Ixway.Economics.{Quotes, Tariffs}
  alias Ixway.Gateway.{BillingPolicy, Key}
  alias Ixway.Operator.Settings
  alias Ixway.Pricing.Seeder
  alias Ixway.Pricing.Table
  setup :setup_authority

  test "hosted scopes require explicit, independent approvals and current permissions" do
    scope = BillingPolicy.scope(nil)

    grants = %{
      scope => %{
        "user:customer" => ~w(view propose customer_approve),
        "user:platform" => ~w(view platform_approve activate),
        "user:both" => Authority.actions()
      }
    }

    Application.put_env(:ixway, Authority, mode: :hosted, grants: grants)

    assert {:error, :forbidden} =
             Governance.propose(scope, "tariff", tariff("3"), "service:admin_api")

    {:ok, doc} = Governance.propose(scope, "tariff", tariff("3"), "user:customer")

    assert {:error, :forbidden} =
             Governance.transition(scope, doc.id, "activate", doc.revision, "user:customer")

    assert {:error, :stale_revision} =
             Governance.transition(scope, doc.id, "customer_approve", "old", "user:customer")

    assert {:ok, _} =
             Governance.transition(scope, doc.id, "customer_approve", doc.revision, "user:both")

    assert {:error, :independent_approval_required} =
             Governance.transition(scope, doc.id, "platform_approve", doc.revision, "user:both")

    assert {:error, :invalid_transition} =
             Governance.transition(scope, doc.id, "activate", doc.revision, "user:platform")

    assert {:ok, _} =
             Governance.transition(
               scope,
               doc.id,
               "platform_approve",
               doc.revision,
               "user:platform"
             )

    assert {:ok, %{state: "active"}} =
             Governance.transition(scope, doc.id, "activate", doc.revision, "user:platform")

    assert Tariffs.all(scope)[doc.subject] == doc.body["tariff"]
    assert {:error, :forbidden} = Governance.get(Ecto.UUID.generate(), doc.id, "user:customer")
    Application.put_env(:ixway, Authority, mode: :hosted, grants: %{})

    assert {:error, :forbidden} =
             Governance.transition(scope, doc.id, "retire", doc.revision, "user:both")
  end

  test "legacy settings, declarations and queued seeding cannot publish hosted prices" do
    Application.put_env(:ixway, Authority, mode: :hosted)
    assert {:error, :managed_pricing} = Settings.put("pricing.tariffs", %{}, "operator")
    assert {:error, :managed_pricing} = Settings.reset("pricing.tariffs", "operator")

    assert {:error, :managed_pricing} =
             Tariffs.save(%{backend: "cloud", model: "m"}, %{}, "operator")

    assert {:error, :managed_pricing} = Table.put_rows([])
    assert {:error, :managed_pricing} = Table.declare(%{})
    assert {:error, :managed_pricing} = Seeder.run()
  end

  test "documents and approval history reject direct rewrites" do
    doc = activate(BillingPolicy.scope(nil), "tariff", tariff("3"))

    {:ok, proposed} =
      Governance.propose(BillingPolicy.scope(nil), "tariff", tariff("4"), "user:owner")

    assert_raise Postgrex.Error, ~r/billing approvals required/, fn ->
      Repo.transaction(
        fn ->
          Repo.query!("UPDATE billing_documents SET state = 'approved' WHERE id = $1", [
            Ecto.UUID.dump!(proposed.id)
          ])
        end,
        mode: :savepoint
      )
    end

    assert_raise Postgrex.Error, ~r/billing documents are immutable/, fn ->
      Repo.transaction(
        fn ->
          Repo.query!("UPDATE billing_documents SET body = '{}' WHERE id = $1", [
            Ecto.UUID.dump!(doc.id)
          ])
        end,
        mode: :savepoint
      )
    end

    assert_raise Postgrex.Error, ~r/billing events are immutable/, fn ->
      Repo.transaction(
        fn ->
          Repo.query!("DELETE FROM billing_events WHERE document_id = $1", [
            Ecto.UUID.dump!(doc.id)
          ])
        end,
        mode: :savepoint
      )
    end
  end

  test "an earlier release's agreement keeps its route price snapshot after replacement" do
    scope = BillingPolicy.scope(nil)
    agreement = agreement(scope)
    replacement = activate(scope, "tariff", tariff("7"))

    assert Tariffs.all(scope)[replacement.subject]["components"] !=
             replacement.body["tariff"]["components"]

    assert BillingPolicy.agreement(scope)["revision"] == agreement.revision
  end

  # ADR-0303: savings agreements, statements and adjustments are retired kinds.
  test "new agreements, statements and adjustments are refused in either mode" do
    scope = BillingPolicy.scope(nil)
    agreement = agreement(scope)

    bodies = %{
      "agreement" =>
        Map.drop(agreement.body, ~w(currency scope baseline actual_tariffs pricing_version)),
      "statement" => statement_params(agreement),
      "adjustment" => %{
        "statement_id" => Ecto.UUID.generate(),
        "amount_usd" => "-1",
        "reason" => "refund",
        "evidence_ref" => "provider:credit"
      }
    }

    for {kind, body} <- bodies do
      assert {:error, :retired_document_kind} =
               Governance.propose(scope, kind, body, "user:owner"),
             kind
    end

    Application.put_env(:ixway, Authority,
      mode: :hosted,
      grants: %{scope => %{"user:both" => Authority.actions()}}
    )

    for {kind, body} <- bodies do
      assert {:error, :retired_document_kind} =
               Governance.propose(scope, kind, body, "user:both"),
             kind
    end

    # A route price is still a proposal like any other.
    assert {:ok, %{kind: "tariff"}} =
             Governance.propose(scope, "tariff", tariff("4"), "user:both")

    {:ok, documents} = Governance.list(scope, "user:both")
    refute Enum.any?(documents, &(&1.kind != "tariff" and &1.state == "proposed"))
  end

  test "an earlier release's documents stay readable and retirable but never take effect" do
    scope = BillingPolicy.scope(nil)
    active = agreement(scope)

    proposed =
      recorded(
        scope,
        "agreement",
        "2101-01-01T00:00:00Z/2101-04-01T00:00:00Z",
        Map.put(active.body, "contract_ref", "contract:2"),
        "proposed"
      )

    approved = recorded(scope, "adjustment", Ecto.UUID.generate(), %{"reason" => "x"}, "approved")

    assert {:ok, read} = Governance.get(scope, active.id, "user:owner")
    assert read.body == active.body and Governance.approved?(read)

    for action <- ~w(customer_approve platform_approve) do
      assert {:error, :retired_document_kind} =
               Governance.transition(scope, proposed.id, action, proposed.revision, "user:owner")
    end

    assert {:error, :retired_document_kind} =
             Governance.transition(
               scope,
               approved.id,
               "activate",
               approved.revision,
               "user:owner"
             )

    for doc <- [proposed, approved, active] do
      assert {:ok, %{state: "retired"}} =
               Governance.transition(scope, doc.id, "retire", doc.revision, "user:owner")
    end

    Projector.refresh()
    assert BillingPolicy.agreement(scope) == nil
    assert Governance.any?()
  end

  test "stale cluster snapshots fail closed and malformed inputs are refused" do
    scope = BillingPolicy.scope(nil)
    agreement(scope)
    [{:snapshot, _, scopes}] = :ets.lookup(BillingPolicy, :snapshot)
    :ets.insert(BillingPolicy, {:snapshot, System.monotonic_time(:millisecond) - 90_001, scopes})
    assert BillingPolicy.agreement(scope) == nil
    Application.put_env(:ixway, Authority, mode: :hosted)
    assert Tariffs.all(scope) == %{}
    assert Terms.datetime(%{}) == {:error, :invalid_datetime}
    assert Terms.decimal("1e999999999") == :error
  end

  test "switching to hosted mode cannot inherit single-actor approval authority" do
    scope = BillingPolicy.scope(nil)
    doc = activate(scope, "tariff", tariff("3"))
    assert Tariffs.all(scope)[doc.subject]
    Application.put_env(:ixway, Authority, mode: :hosted)
    Projector.refresh()
    assert Tariffs.all(scope) == %{}
    refute Governance.approved?(doc)
  end

  test "changing a key financial scope invalidates its quote even when both have no tariff" do
    key = %Key{id: Ecto.UUID.generate(), project_id: BillingPolicy.scope(nil)}

    refute Quotes.route_version(key) ==
             Quotes.route_version(%{key | project_id: Ecto.UUID.generate()})
  end
end
