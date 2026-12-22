defmodule Ixway.Gateway.ProfileAccessTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.{Intent, ProfileAccess}

  test "scoped keys refuse explicit routes, missing profiles and other profiles" do
    key = %{allowed_intents: ["ixway/private"]}
    assert :ok = ProfileAccess.authorize(key, %{intent: %{name: "ixway/private"}})
    assert {:error, :profile_forbidden} = ProfileAccess.authorize(key, %{intent: nil})

    assert {:error, :profile_forbidden} =
             ProfileAccess.authorize(key, %{intent: %{name: "ixway/other"}})

    assert :ok = ProfileAccess.authorize(%{}, %{intent: nil})
  end

  test "headers can tighten but cannot relax profile boundaries" do
    intent =
      Intent.from_config!(%{
        name: "ixway/private",
        capability: :frontier,
        residency: :local_only,
        max_cost_per_mtok: "2",
        latency: 1000,
        targets: [%{backend: "local", model: "model"}]
      })

    {:ok, overrides} =
      Intent.parse_headers(%{
        "x-ixway-capability" => "light",
        "x-ixway-residency" => "any",
        "x-ixway-max-cost-per-mtok" => "20",
        "x-ixway-latency-slo-ms" => "10000"
      })

    result = Intent.constraints(intent, overrides, [])
    assert result.capability == :frontier
    assert result.residency == :local_only
    assert result.slo_ms == 1000
    assert Decimal.equal?(result.max_cost_per_mtok, 2)
  end
end
