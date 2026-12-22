defmodule Ixway.Observe.RequestOutcomeTest do
  @moduledoc """
  The in-memory derivation on its own; `Ixway.Query.RequestOutcomeAgreementTest`
  holds it to the SQL and to the badge.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Refusal
  alias Ixway.Observe.RequestOutcome

  doctest RequestOutcome

  test "every refusal dimension refuses, and only on a gateway error" do
    for dimension <- Refusal.dimensions() do
      error = %{"dimension" => dimension}
      assert RequestOutcome.of("gateway_error", error) == "refused"
      assert RequestOutcome.of("upstream_error", error) == "failed"
      assert RequestOutcome.of("ok", error) == "ok"
    end
  end

  test "a status the ledger does not store has no outcome" do
    assert RequestOutcome.of("mystery", nil) == nil
    assert RequestOutcome.of(nil, %{"dimension" => "rpm"}) == nil
  end
end
