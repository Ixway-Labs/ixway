defmodule Ixway.Pricing.OnPremTest do
  @moduledoc """
  On-prem cost is three numbers, not one, and the gap between them is the
  finding — not a rounding detail.

  The claim is that amortization runs roughly 3× to 7× the marginal
  number on real homelab hardware and that idle draw dominates. If the
  arithmetic here does not reproduce that shape, the cost report either
  flatters or damns self-hosting by an order of magnitude, and the one thing
  ixway uniquely offers — telling you whether your on-prem is actually
  winning — becomes worthless.

  Async, though this file resets and writes the node-global `Utilization`
  window table: the only other writers — `Observe.Writer` on the pipeline
  path, and the fleet/gateway test modules — live in `async: false` modules,
  which never overlap the async phase. Re-check if any of those go async.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Utilization
  alias Ixway.Pricing.OnPrem

  # A Mac Mini: cheap, low-draw, mostly idle. The clean case.
  @mac_mini %{
    idle_watts: 7,
    peak_watts: 55,
    usd_per_kwh: 0.18,
    capital_usd: 1400,
    amortization_months: 36
  }

  setup do
    Utilization.reset()
    on_exit(&Utilization.reset/0)
    :ok
  end

  defp gt(a, b), do: Decimal.compare(a, b) == :gt

  test "a backend with no declared hardware reports unknown" do
    # Not zero: inventing a cost the operator never supplied is the silent $0
    # in a different costume.
    assert OnPrem.compute(nil, "b", 10_000) == :unknown
  end

  test "partial declared facts never become a priced zero or an incomplete monthly host budget" do
    Utilization.put_window("partial", :timer.minutes(10), :timer.minutes(5))

    for key <- Map.keys(@mac_mini) do
      incomplete = Map.delete(@mac_mini, key)
      refute OnPrem.model_complete?(incomplete)
      assert OnPrem.compute(incomplete, "partial", 10_000) == :unknown
      assert OnPrem.monthly_fixed_usd(incomplete) == :unknown
    end

    assert OnPrem.compute(%{}, "partial", 10_000) == :unknown
    assert OnPrem.compute(%{peak_watts: 100}, "partial", 10_000) == :unknown
  end

  test "explicit zero cost facts remain distinct from missing facts" do
    Utilization.put_window("zero", :timer.minutes(10), :timer.minutes(5))
    model = %{idle_watts: 0, peak_watts: 0, usd_per_kwh: 0, capital_usd: 0}
    assert OnPrem.model_complete?(model)
    assert {:ok, %{amortized_observed: cost}} = OnPrem.compute(model, "zero", 10_000)
    assert Decimal.equal?(cost, Decimal.new(0))
  end

  test "the marginal number is delta power only" do
    {:ok, breakdown} = OnPrem.compute(@mac_mini, "b", 3_600_000)

    # One hour at (55 - 7) W and $0.18/kWh = 0.048 kW * 0.18 = $0.00864.
    assert Decimal.equal?(breakdown.marginal, Decimal.new("0.008640"))
  end

  test "amortized at saturation adds capital and idle draw" do
    {:ok, breakdown} = OnPrem.compute(@mac_mini, "b", 3_600_000)

    # $1400 over 36 months of wall-clock ($0.0533/hr) plus 7 W idle
    # ($0.0013/hr). Capital dominates by ~40x, which is why "just the power
    # bill" understates owned hardware so badly.
    assert Decimal.equal?(breakdown.amortized_saturated, Decimal.new("0.063172"))

    # Even fully saturated, amortization is ~7.3x marginal — the top of the
    # 3x-7x band, and this is the *best* case.
    ratio = Decimal.div(breakdown.amortized_saturated, breakdown.marginal) |> Decimal.to_float()
    assert_in_delta ratio, 7.3, 0.3
  end

  test "a mostly-idle box charges far more per request than a busy one" do
    # This is the whole reason utilization cannot be a configured constant.
    Utilization.put_window("idle-box", :timer.minutes(10), :timer.minutes(1))
    Utilization.put_window("busy-box", :timer.minutes(10), :timer.minutes(9))

    {:ok, idle} = OnPrem.compute(@mac_mini, "idle-box", 3_600_000)
    {:ok, busy} = OnPrem.compute(@mac_mini, "busy-box", 3_600_000)

    assert_in_delta idle.utilization, 0.1, 0.01
    assert_in_delta busy.utilization, 0.9, 0.01

    # Same hardware, same request, ~9x apart — inside the 2.5x-36x band in
    # which a cached constant goes wrong.
    ratio =
      Decimal.div(idle.amortized_observed, busy.amortized_observed) |> Decimal.to_float()

    assert ratio > 4.0
  end

  test "at realistic homelab utilization the multiple is enormous" do
    # 20% utilization — generous for a personal box. The fixed cost spreads
    # over a fifth of the hours, so each request carries five times the share.
    Utilization.put_window("homelab", :timer.minutes(29), :timer.seconds(348))

    {:ok, breakdown} = OnPrem.compute(@mac_mini, "homelab", 3_600_000)

    ratio =
      Decimal.div(breakdown.amortized_observed, breakdown.marginal) |> Decimal.to_float()

    # ~32x marginal, inside the 2.5x-36x band in which a cached constant
    # goes wrong. Reporting the marginal number as "the cost of running
    # locally" would understate it by this factor — which is precisely the
    # error that makes self-hosting look free.
    assert ratio > 25.0
    assert ratio < 40.0
  end

  test "without enough window, the observed basis is nil rather than a guess" do
    # A utilization derived from three seconds of observation would produce a
    # confident cost wrong by orders of magnitude.
    Utilization.put_window("fresh", :timer.seconds(5), :timer.seconds(4))

    {:ok, breakdown} = OnPrem.compute(@mac_mini, "fresh", 10_000)

    assert breakdown.amortized_observed == nil
    assert breakdown.utilization == nil
    # The bases that need no measurement are still reported.
    assert gt(breakdown.amortized_saturated, Decimal.new(0))
  end

  test "a short request does not round to zero" do
    # Local costs are small; truncating early would arrive at the silent $0 by
    # rounding rather than by omission.
    Utilization.put_window("b", :timer.minutes(29), :timer.minutes(3))

    {:ok, breakdown} = OnPrem.compute(@mac_mini, "b", 8_000)

    assert gt(breakdown.amortized_observed, Decimal.new(0))
  end

  test "expired occupancy cannot price a new request from old work" do
    Utilization.put_window("stale", :timer.minutes(31), :timer.minutes(3))
    assert Utilization.observed("stale") == :unknown
    assert {:ok, %{amortized_observed: nil}} = OnPrem.compute(@mac_mini, "stale", 5_000)
  end

  test "legacy ledger basis declines shared and known-parallel resources" do
    assert OnPrem.ledger_basis_complete?(%{max_parallel: 1})
    assert OnPrem.ledger_basis_complete?(%{})
    refute OnPrem.ledger_basis_complete?(%{max_parallel: 2})
    refute OnPrem.ledger_basis_complete?(%{resource_group: "gpu-0"})
  end
end
