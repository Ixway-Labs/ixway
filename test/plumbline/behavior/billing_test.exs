defmodule Ixway.Gateway.BillingIntervalTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.BillingPolicy

  @moduletag obligation: "billing.interval"

  @body %{"effective_from" => "2026-08-01T00:00:00Z", "effective_to" => "2026-08-02T00:00:00Z"}

  @tag scenario: "renewal"
  test "uses half-open UTC windows with no overlap at renewal" do
    refute BillingPolicy.active?(@body, ~U[2026-07-31 23:59:59.999999Z])
    assert BillingPolicy.active?(@body, ~U[2026-08-01 00:00:00Z])
    assert BillingPolicy.active?(@body, ~U[2026-08-01 23:59:59.999999Z])
    refute BillingPolicy.active?(@body, ~U[2026-08-02 00:00:00Z])
    refute BillingPolicy.active?(@body, ~U[2026-08-03 00:00:00Z])
  end

  @tag scenario: "invalid"
  test "missing, invalid or non-UTC agreement boundaries are inactive" do
    for key <- Map.keys(@body), value <- [nil, "", "invalid", "2026-08-01T12:00:00+01:00"] do
      refute BillingPolicy.active?(Map.put(@body, key, value), ~U[2026-08-01 12:00:00Z])
    end
  end
end
