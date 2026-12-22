defmodule Ixway.Pricing.DeclareTest do
  @moduledoc """
  New pricing sources carry provenance, and `UNPRICED` stays first-class.

  The substance is the *time dimension*, which ADR-0005 says is the one thing
  no catalog will ever have and the one thing that cannot be retrofitted. A
  declaration that merely accumulated left two rows in force at once — the
  resolver picked correctly and an auditor could not tell which rate was the
  contract on a given day. Superseding is what makes "the price in effect
  then" a single answer.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Pricing
  alias Ixway.Pricing.{PriceRow, Table}

  @model "declare-test-model"

  defp declare!(attrs) do
    {:ok, row} =
      Table.declare(
        Map.merge(
          %{
            pattern: @model,
            usage_type: "input",
            provenance: "negotiated",
            source_ref: "contract-7"
          },
          attrs
        )
      )

    row
  end

  defp rows do
    Repo.all(from p in PriceRow, where: p.pattern == @model, order_by: p.effective_from)
  end

  describe "provenance" do
    test "a negotiated rate must say where its number came from" do
      assert {:error, changeset} =
               Table.declare(%{
                 pattern: @model,
                 usage_type: "input",
                 usd_per_million: Decimal.new("2.00"),
                 effective_from: ~U[2026-01-01 00:00:00Z],
                 provenance: "negotiated"
               })

      assert %{source_ref: [message]} = errors_on(changeset)
      assert message =~ "contract or ticket"
    end

    test "a catalog rate needs none — its source is the mechanism that wrote it" do
      assert {:ok, row} =
               Table.declare(%{
                 pattern: @model,
                 usage_type: "input",
                 usd_per_million: Decimal.new("3.00"),
                 effective_from: ~U[2026-01-01 00:00:00Z],
                 provenance: "catalog"
               })

      assert row.source_ref == nil
    end
  end

  describe "superseding" do
    test "a new rate closes the one it replaces at exactly its own start" do
      declare!(%{usd_per_million: Decimal.new("3.00"), effective_from: ~U[2026-01-01 00:00:00Z]})
      declare!(%{usd_per_million: Decimal.new("2.00"), effective_from: ~U[2026-06-01 00:00:00Z]})

      [old, new] = rows()

      assert old.effective_to == ~U[2026-06-01 00:00:00Z]
      assert new.effective_to == nil
    end

    test "history keeps pricing at the rate that was in force then" do
      declare!(%{usd_per_million: Decimal.new("3.00"), effective_from: ~U[2026-01-01 00:00:00Z]})
      declare!(%{usd_per_million: Decimal.new("2.00"), effective_from: ~U[2026-06-01 00:00:00Z]})

      usage = %{"input_tokens" => 1_000_000, "input_includes_cached" => false}

      # The claim ADR-0005 exists for: a three-month-old request re-prices at
      # the old rate, not at today's.
      assert Decimal.compare(
               Pricing.cost(@model, usage, ~U[2026-03-01 00:00:00Z]).cost_usd,
               Decimal.new(3)
             ) == :eq

      assert Decimal.compare(
               Pricing.cost(@model, usage, ~U[2026-08-01 00:00:00Z]).cost_usd,
               Decimal.new(2)
             ) == :eq
    end

    test "a negotiated rate does not close a catalog row" do
      declare!(%{
        usd_per_million: Decimal.new("3.00"),
        effective_from: ~U[2026-01-01 00:00:00Z],
        provenance: "catalog",
        source_ref: nil
      })

      declare!(%{usd_per_million: Decimal.new("2.00"), effective_from: ~U[2026-06-01 00:00:00Z]})

      catalog = Enum.find(rows(), &(&1.provenance == "catalog"))

      # Two different claims about the same model. Provenance rank already
      # decides between them; closing one would destroy the list price.
      assert catalog.effective_to == nil
    end

    test "a per-deployment rate closes only its own deployment's row" do
      declare!(%{usd_per_million: Decimal.new("3.00"), effective_from: ~U[2026-01-01 00:00:00Z]})

      declare!(%{
        usd_per_million: Decimal.new("1.00"),
        effective_from: ~U[2026-06-01 00:00:00Z],
        backend_id: "eu-west"
      })

      unscoped = Enum.find(rows(), &is_nil(&1.backend_id))
      assert unscoped.effective_to == nil

      usage = %{"input_tokens" => 1_000_000, "input_includes_cached" => false}
      at = ~U[2026-08-01 00:00:00Z]

      assert Decimal.compare(Pricing.cost(@model, usage, at, "eu-west").cost_usd, Decimal.new(1)) ==
               :eq

      assert Decimal.compare(Pricing.cost(@model, usage, at, "us-east").cost_usd, Decimal.new(3)) ==
               :eq
    end
  end

  describe "UNPRICED stays first-class" do
    test "a model whose only rate has been superseded and ended prices as unknown" do
      row =
        declare!(%{
          usd_per_million: Decimal.new("3.00"),
          effective_from: ~U[2026-01-01 00:00:00Z]
        })

      # A rate withdrawn rather than replaced — the provider stopped selling
      # the model. Everything after it is UNPRICED, never $0.
      Repo.update!(Ecto.Changeset.change(row, effective_to: ~U[2026-02-01 00:00:00Z]))
      Table.refresh()

      usage = %{"input_tokens" => 1_000_000, "input_includes_cached" => false}
      costing = Pricing.cost(@model, usage, ~U[2026-08-01 00:00:00Z])

      assert costing.unpriced
      assert costing.cost_usd == nil
    end
  end
end
