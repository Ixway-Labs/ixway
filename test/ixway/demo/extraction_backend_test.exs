defmodule Ixway.Demo.ExtractionBackendTest do
  use ExUnit.Case, async: false
  alias Ixway.Demo.ExtractionBackend, as: Backend

  test "exact digest and tier admission, conflict refusal, and cleanup" do
    label = %{"summary" => "Authored fixture"}
    assert {:error, :unknown_fixture_digest} = Backend.label_turn("known")
    assert {:ok, registry} = Backend.registry([{:turn, "known", label}])

    assert :ok =
             Backend.with_registry(registry, fn ->
               assert {:ok, %{label: ^label, model_id: model}} = Backend.label_turn("known")
               assert String.starts_with?(model, "demo-fixture/catalog-v")
               assert {:error, :unknown_fixture_digest} = Backend.label_turn("changed")
               assert {:error, :unknown_fixture_digest} = Backend.label_call("known")
               :ok
             end)

    assert {:error, :unknown_fixture_digest} = Backend.label_turn("known")

    assert {:error, :conflicting_fixture_digest} =
             Backend.registry([
               {:turn, "same", label},
               {:turn, "same", %{"summary" => "conflict"}}
             ])

    assert_raise RuntimeError, fn ->
      Backend.with_registry(registry, fn -> raise "interrupted" end)
    end

    assert {:error, :unknown_fixture_digest} = Backend.label_turn("known")
  end
end
