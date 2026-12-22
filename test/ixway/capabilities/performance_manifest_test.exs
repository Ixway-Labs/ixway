defmodule Ixway.Capabilities.PerformanceManifestTest do
  use ExUnit.Case, async: true

  alias Ixway.Capabilities.PerformanceManifest

  @now ~U[2026-10-01 18:00:00Z]

  defp topology do
    %{
      "backends" => [
        %{"id" => "gpu", "model_profiles" => %{"model" => %{"revision" => "weights-1"}}}
      ],
      "declared_capabilities" => [
        %{
          "backend" => "gpu",
          "model" => "model",
          "class" => "standard",
          "capabilities" => ["tools"]
        }
      ]
    }
  end

  defp manifest do
    %{
      "schema_version" => 1,
      "generation" => "cluster-1",
      "source_ref" => "reviewed-evaluation",
      "evaluated_at" => DateTime.to_iso8601(DateTime.add(@now, -60, :second)),
      "expires_at" => DateTime.to_iso8601(DateTime.add(@now, 86_400, :second)),
      "models" => [
        %{
          "id" => "catalog/model",
          "revision" => "weights-1",
          "tier" => "frontier",
          "confidence" => 0.9,
          "axes" => [
            %{"name" => "coding", "value" => 0.8, "unit" => "fraction", "confidence" => 0.95}
          ],
          "targets" => [%{"backend" => "gpu", "model" => "model"}]
        }
      ]
    }
  end

  test "public proposals preserve capabilities and require explicit review" do
    assert {:ok, proposal} = PerformanceManifest.review(manifest(), topology(), now: @now)
    assert proposal["activation"] == "proposal_only"
    assert proposal["approved_targets"] == [%{"backend" => "gpu", "model" => "model"}]
    assert [row] = proposal["models"]
    assert row["class"] == "frontier"
    assert row["previous_class"] == "standard"
    assert row["capabilities"] == ["tools"]
    assert row["revision_verified"]
    assert row["evidence"]["axes"] == hd(manifest()["models"])["axes"]
    assert hd(topology()["declared_capabilities"])["class"] == "standard"
  end

  test "stale and future evaluations cannot become proposals" do
    assert {:error, _} =
             PerformanceManifest.review(
               Map.put(manifest(), "expires_at", DateTime.to_iso8601(@now)),
               topology(),
               now: @now
             )

    assert {:error, _} =
             PerformanceManifest.review(
               Map.put(
                 manifest(),
                 "evaluated_at",
                 DateTime.to_iso8601(DateTime.add(@now, 1, :second))
               ),
               topology(),
               now: @now
             )
  end

  test "known artifacts and inventory bind the imported classifications" do
    changed =
      put_in(
        topology(),
        ["backends", Access.at(0), "model_profiles", "model", "revision"],
        "weights-2"
      )

    assert {:error, "Model artifact revision changed."} =
             PerformanceManifest.review(manifest(), changed, now: @now)

    assert {:error, _} =
             PerformanceManifest.review(manifest(), Map.put(topology(), "backends", []),
               now: @now
             )

    assert {:error, _} =
             PerformanceManifest.review(
               manifest(),
               Map.put(topology(), "declared_capabilities", []),
               now: @now
             )
  end

  test "duplicate bindings or axes cannot silently overwrite another proposal" do
    duplicate =
      update_in(manifest(), ["models"], fn [model] ->
        [model, Map.put(model, "id", "other-identity")]
      end)

    assert {:error, "Duplicate model target binding."} =
             PerformanceManifest.review(duplicate, topology(), now: @now)

    duplicate_axis = update_in(manifest(), ["models", Access.at(0), "axes"], &(&1 ++ &1))

    assert {:error, "Duplicate performance axis."} =
             PerformanceManifest.review(duplicate_axis, topology(), now: @now)
  end

  test "a model identity cannot carry contradictory quality across hardware targets" do
    duplicate =
      update_in(manifest(), ["models"], fn [model] -> [model, Map.put(model, "tier", "light")] end)

    assert {:error, "Duplicate external model identity and revision."} =
             PerformanceManifest.review(duplicate, topology(), now: @now)
  end

  test "quality comes from an explicit tier, never a hardware rate" do
    for {field, value} <- [{"tier", "fast"}, {"confidence", 1.1}, {"prefill_tps", 1000}] do
      invalid = update_in(manifest(), ["models", Access.at(0)], &Map.put(&1, field, value))
      assert {:error, _} = PerformanceManifest.review(invalid, topology(), now: @now)
    end
  end

  test "unverified remote revision remains visible for operator review" do
    unknown = put_in(topology(), ["backends", Access.at(0), "model_profiles"], %{})
    assert {:ok, proposal} = PerformanceManifest.review(manifest(), unknown, now: @now)
    refute hd(proposal["models"])["revision_verified"]
  end

  test "JSON decoding bounds size and refuses nonobjects without echoing the payload" do
    assert {:ok, value} = PerformanceManifest.decode(Jason.encode!(manifest()))
    assert value == manifest()
    assert {:error, message} = PerformanceManifest.decode("synthetic-private-data")
    refute message =~ "synthetic-private-data"
    assert {:error, _} = PerformanceManifest.decode("[]")
    assert {:error, _} = PerformanceManifest.decode(String.duplicate(" ", 1_048_577))
  end
end
