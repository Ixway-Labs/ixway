defmodule Ixway.Economics.CatalogTest do
  use ExUnit.Case, async: true
  alias Ixway.Economics.{Catalog, Tariff}

  @fixture Path.expand("../../fixtures/pricing/llmdb_pr334.json", __DIR__)
  @metadata %{
    "source" => "reviewed-fixture",
    "coverage" => "tokens",
    "effective_from" => "2026-01-01T00:00:00Z"
  }

  test "reference catalog tariffs retain their complete graph or explain a refusal" do
    for model <- Jason.decode!(File.read!(@fixture))["models"] do
      case Catalog.propose(model, @metadata) do
        {:ok, proposal} ->
          assert proposal["evaluator"] == "req_llm"
          assert proposal["upstream_pricing"] == model["pricing"]
          assert proposal["pricing_context"] == %{}

        {:error, reason} ->
          assert is_binary(Catalog.explain(reason))
      end
    end

    assert Catalog.explain(:unsupported_modifier) =~ "pinned evaluator"
  end

  test "source annotations and mode labels survive without becoming predicates" do
    model = annotated_model()
    assert {:ok, proposal} = Catalog.propose(model, @metadata)
    assert Enum.all?(proposal["components"], &(&1["when"] == %{}))
    assert proposal["catalog"]["sources_checked_at"] == "2026-09-22"
    assert proposal["effective_from"] == @metadata["effective_from"]
    assert proposal["catalog"]["components"] |> hd() |> Map.fetch!("mode") == "standard"
    assert proposal["catalog"]["source_urls"] == ["https://example.test/pricing"]

    assert {:ok, original} = Tariff.normalize(proposal)
    changed = put_in(proposal, ["catalog", "sources_checked_at"], "2026-09-23")
    assert {:ok, newer} = Tariff.normalize(changed)
    refute original["revision"] == newer["revision"]
  end

  test "integer lt and gte boundaries price the whole request at the exact boundary" do
    model = annotated_model()

    components =
      for c <- model.pricing.components,
          {suffix, condition, rate} <- [
            {"short", %{lt: 200_000}, 1.0},
            {"long", %{gte: 200_000}, 2.0}
          ],
          do:
            %{c | id: c.id <> "." <> suffix, rate: rate}
            |> Map.put(:applies_when, %{input_tokens: condition})

    model = put_in(model, [:pricing, :components], components)
    assert {:ok, proposal} = Catalog.propose(model, %{@metadata | "coverage" => "request"})
    assert {:ok, tariff} = Tariff.normalize(proposal)
    short = Tariff.estimate(tariff, 199_999, 1, %{})
    long = Tariff.estimate(tariff, 200_000, 1, %{})
    assert Decimal.equal?(short.cost_usd, Decimal.new("0.2"))
    assert Decimal.equal?(long.cost_usd, Decimal.new("0.400002"))
  end

  test "malformed, unknown and marginal boundary semantics fail closed" do
    for applies <- [
          %{input_tokens: %{future: 2}}
        ] do
      model =
        update_in(annotated_model(), [:pricing, :components], fn cs ->
          Enum.map(cs, &Map.put(&1, :applies_when, applies))
        end)

      assert {:error, {:component, _, :unsupported_conditions}} =
               Catalog.propose(model, @metadata)
    end

    model =
      update_in(annotated_model(), [:pricing, :components], fn cs ->
        Enum.map(
          cs,
          &Map.merge(&1, %{
            charge_scope: "marginal",
            applies_when: %{input_tokens: %{gte: 200_000}}
          })
        )
      end)

    assert {:error, {:component, _, :unsupported_conditions}} = Catalog.propose(model, @metadata)
  end

  defp annotated_model do
    %{
      id: "annotated",
      provider: "fixture",
      extra: %{
        pricing: %{
          sources_checked_at: "2026-09-22",
          source_urls: ["https://example.test/pricing"]
        }
      },
      pricing: %{
        currency: "USD",
        components:
          for(
            meter <- ~w(input output),
            do: %{
              id: "token." <> meter,
              kind: "token",
              unit: "token",
              meter: meter <> "_tokens",
              per: 1_000_000,
              rate: 1.0,
              charge_scope: "full_request",
              mode: "standard",
              source: "provider_docs",
              notes: "Published base rate"
            }
          )
      }
    }
  end

  test "catalog import preserves threshold and service conditions; unknown modifiers fail closed" do
    cs =
      for meter <- ~w(input_tokens output_tokens),
          do: %{
            id: meter,
            meter: meter,
            kind: "token",
            unit: "token",
            per: 1_000_000,
            rate: 2.0,
            charge_scope: "full_request",
            applies_when: %{input_tokens: %{gt: 200_000}, service_tier: "priority"}
          }

    metadata = %{
      "source" => "reviewed-fixture",
      "coverage" => "tokens",
      "effective_from" => "2026-01-01T00:00:00Z"
    }

    model = %{pricing: %{currency: "USD", components: cs}}
    assert {:ok, t} = Catalog.propose(model, metadata)

    assert hd(t["components"])["when"] == %{
             "input_tokens_gt" => 200_000,
             "service_tier" => "priority"
           }

    assert {:error, _} =
             Catalog.propose(
               put_in(model, [:pricing, :components], [
                 Map.put(hd(cs), :unknown_modifier, 2) | tl(cs)
               ]),
               metadata
             )

    assert {:error, _} =
             Catalog.propose(
               put_in(model, [:pricing, :components], [Map.put(hd(cs), :multiplier, 2) | tl(cs)]),
               metadata
             )

    assert {:error, _} =
             Catalog.propose(
               put_in(model, [:pricing, :components], [Map.delete(hd(cs), :charge_scope) | tl(cs)]),
               metadata
             )
  end

  test "malformed tariff values and non-finite decimals are validation errors" do
    for value <- [
          nil,
          [],
          %{
            "currency" => "USD",
            "source" => "test",
            "coverage" => "request",
            "effective_from" => 3
          }
        ] do
      assert {:error, _} = Tariff.normalize(value)
    end

    for rate <- ["NaN", "Infinity", "-1"] do
      c = %{
        "id" => "i",
        "meter" => "input",
        "rate" => rate,
        "per" => 1,
        "charge_scope" => "full_request"
      }

      t = %{
        "currency" => "USD",
        "source" => "test",
        "coverage" => "request",
        "effective_from" => "2026-01-01T00:00:00Z",
        "components" => [c, Map.put(c, "id", "o")]
      }

      assert {:error, _} = Tariff.normalize(t)
    end
  end
end
