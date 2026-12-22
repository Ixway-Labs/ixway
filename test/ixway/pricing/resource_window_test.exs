defmodule Ixway.Pricing.ResourceWindowTest do
  use ExUnit.Case, async: true
  alias Ixway.Gateway.Backend
  alias Ixway.Pricing.{OnPrem, ResourceWindow}

  @hardware %{
    idle_watts: 10,
    peak_watts: 100,
    usd_per_kwh: 0.20,
    capital_usd: 2_000,
    amortization_months: 36
  }
  @now 10_000_000

  defp backend(id), do: %Backend{id: id, engine: :ollama, resource_group: "shared-gpu"}

  defp row(id, first, last, status \\ :ok),
    do: %{
      id: id,
      upstream_started_at: DateTime.from_unix!(first, :millisecond),
      completed_at: DateTime.from_unix!(last, :millisecond),
      status: status
    }

  test "a concurrent burst on two backend IDs allocates one resource power and capital budget" do
    first = @now - 2_000
    last = @now - 1_000

    state =
      ResourceWindow.new(@now - 600_000)
      |> ResourceWindow.record(row("one", first, last), backend("a"), @now)
      |> ResourceWindow.record(row("two", first, last), backend("b"), @now)

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)

    assert snapshot.occupied_ms == 1_000
    assert snapshot.request_ms == 2_000
    assert snapshot.by_backend_ms == %{"a" => 1_000, "b" => 1_000}
    assert snapshot.complete?
    assert {:ok, estimate} = OnPrem.resource_window(@hardware, snapshot)
    assert estimate.source == :estimated_declared_power
    assert estimate.physical_utilization == nil
    assert Decimal.equal?(estimate.marginal, Decimal.new("0.000005"))
    allocated = Enum.reduce(Map.values(estimate.allocations), Decimal.new(0), &Decimal.add/2)
    assert Decimal.equal?(allocated, estimate.total)
    assert Decimal.compare(estimate.allocations["a"], estimate.total) == :lt
  end

  test "failed and interrupted consumed intervals count, duplicate deliveries do not" do
    first = row("failed", @now - 3_000, @now - 2_000, :upstream_error)
    second = row("cancelled", @now - 2_500, @now - 1_000, :client_cancelled)

    state =
      ResourceWindow.new(@now - 60_000)
      |> ResourceWindow.record(first, backend("a"), @now)
      |> ResourceWindow.record(second, backend("b"), @now)
      |> ResourceWindow.record(first, backend("a"), @now)

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert snapshot.interval_count == 2
    assert snapshot.occupied_ms == 2_000
    assert snapshot.request_ms == 2_500
  end

  test "missing intervals and absent resource facts cannot become free allocations" do
    state =
      ResourceWindow.new(@now - 60_000)
      |> ResourceWindow.record(row("known", @now - 2_000, @now - 1_000), backend("a"), @now)
      |> ResourceWindow.record(
        %{id: "missing", completed_at: DateTime.from_unix!(@now, :millisecond)},
        backend("b"),
        @now
      )

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert snapshot.state == :incomplete
    refute snapshot.complete?
    assert snapshot.missing_intervals == 1
    assert OnPrem.resource_window(@hardware, snapshot) == :unknown
    assert OnPrem.resource_window(nil, %{snapshot | complete?: true}) == :unknown
    assert OnPrem.resource_window(%{peak_watts: 100}, %{snapshot | complete?: true}) == :unknown
  end

  test "windows expire idle work and clip intervals crossing their boundary" do
    state =
      ResourceWindow.new(@now - 3_600_000)
      |> ResourceWindow.record(row("old", @now - 1_900_000, @now - 1_850_000), backend("a"), @now)
      |> ResourceWindow.record(
        row("crossing", @now - 1_850_000, @now - 1_700_000),
        backend("b"),
        @now
      )

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert snapshot.window_ms == 1_800_000
    assert snapshot.occupied_ms == 100_000
    assert snapshot.by_backend_ms == %{"b" => 100_000}
    expired = ResourceWindow.project(state, "resource:shared-gpu", @now + 1_800_000)
    assert expired.state == :unknown
    assert OnPrem.resource_window(@hardware, expired) == :unknown
  end

  test "small budget rounding conserves cost without a negative remainder" do
    state =
      Enum.reduce(["a", "b", "c"], ResourceWindow.new(@now - 60_000), fn id, state ->
        ResourceWindow.record(state, row(id, @now - 2_000, @now - 1_000), backend(id), @now)
      end)

    model = %{idle_watts: 0, peak_watts: 3.6, usd_per_kwh: 1, capital_usd: 0}
    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert {:ok, estimate} = OnPrem.resource_window(model, snapshot)

    assert Enum.all?(
             Map.values(estimate.allocations),
             &(Decimal.compare(&1, Decimal.new(0)) != :lt)
           )

    assert Decimal.equal?(
             Enum.reduce(Map.values(estimate.allocations), Decimal.new(0), &Decimal.add/2),
             estimate.total
           )
  end

  test "retention scanning is amortized across received settlements" do
    initial = ResourceWindow.new(@now)
    first = ResourceWindow.record(initial, row("one", @now, @now + 100), backend("a"), @now + 100)
    assert first.pruned_at == @now

    later =
      ResourceWindow.record(first, row("two", @now + 200, @now + 300), backend("a"), @now + 300)

    assert later.pruned_at == @now

    expired =
      ResourceWindow.record(
        later,
        row("three", @now + 2_000, @now + 2_100),
        backend("a"),
        @now + 2_100
      )

    assert expired.pruned_at == @now + 2_100
  end

  defp usage_interval(id, key, first, last, cost \\ @hardware) do
    %{
      "backend_id" => id,
      "resource_key" => key,
      "cost_model" => cost && Map.new(cost, fn {key, value} -> {Atom.to_string(key), value} end),
      "upstream_started_at" =>
        first && DateTime.from_unix!(first, :millisecond) |> DateTime.to_iso8601(),
      "completed_at" => last && DateTime.from_unix!(last, :millisecond) |> DateTime.to_iso8601()
    }
  end

  defp usage_row(id, intervals, complete \\ true) do
    %{
      id: id,
      backend_id: "final-cloud",
      local_resource_usage: %{"version" => 1, "complete" => complete, "intervals" => intervals}
    }
  end

  test "a failed local attempt preceding cloud success retains immutable resource and cost identities" do
    usage =
      usage_row("cloud-success", [
        usage_interval("removed-local", "resource:old-gpu", @now - 2_000, @now - 1_000)
      ])

    state = ResourceWindow.new(@now - 60_000) |> ResourceWindow.record_usage(usage, @now)
    snapshot = ResourceWindow.project(state, "resource:old-gpu", @now)

    assert snapshot.complete?
    assert snapshot.occupied_ms == 1_000
    assert snapshot.by_backend_ms == %{"removed-local" => 1_000}
    assert {:ok, _estimate} = OnPrem.resource_window(@hardware, snapshot)
    assert OnPrem.resource_window(%{@hardware | capital_usd: 10_000}, snapshot) == :unknown
    assert ResourceWindow.project(state, "resource:new-gpu", @now).state == :unknown

    duplicate = ResourceWindow.record_usage(state, usage, @now)
    assert ResourceWindow.project(duplicate, "resource:old-gpu", @now).interval_count == 1
  end

  test "multiple local attempts count separately while unknown immutable facts refuse allocation" do
    attempts = [
      usage_interval("a", "resource:shared-gpu", @now - 3_000, @now - 2_000),
      usage_interval("a", "resource:shared-gpu", @now - 2_500, @now - 1_000)
    ]

    state =
      ResourceWindow.new(@now - 60_000)
      |> ResourceWindow.record_usage(usage_row("retry", attempts), @now)

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert snapshot.interval_count == 2
    assert snapshot.occupied_ms == 2_000
    assert snapshot.request_ms == 2_500

    unknown = usage_interval("b", "resource:shared-gpu", @now - 2_000, @now - 1_000, nil)
    state = ResourceWindow.record_usage(state, usage_row("unknown-model", [unknown]), @now)

    assert OnPrem.resource_window(
             @hardware,
             ResourceWindow.project(state, "resource:shared-gpu", @now)
           ) == :unknown
  end

  test "atom and wire keys retain equivalent immutable numeric budgets" do
    atom_usage = %{
      id: "atom-usage",
      local_resource_usage: %{
        version: 1,
        complete: true,
        intervals: [
          %{
            backend_id: "a",
            resource_key: "resource:shared-gpu",
            cost_model: @hardware,
            upstream_started_at:
              DateTime.from_unix!(@now - 2_000, :millisecond) |> DateTime.to_iso8601(),
            completed_at: DateTime.from_unix!(@now - 1_000, :millisecond) |> DateTime.to_iso8601()
          }
        ]
      }
    }

    equivalent =
      usage_interval("b", "resource:shared-gpu", @now - 2_000, @now - 1_000, %{
        @hardware
        | capital_usd: 2000.0
      })

    state =
      ResourceWindow.new(@now - 60_000)
      |> ResourceWindow.record_usage(atom_usage, @now)
      |> ResourceWindow.record_usage(usage_row("wire-usage", [equivalent]), @now)

    snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
    assert length(snapshot.immutable_cost_models) == 1
    assert {:ok, _estimate} = OnPrem.resource_window(@hardware, snapshot)
  end

  test "legacy, malformed, overflowed and untimed attempt messages cannot claim complete coverage" do
    known = usage_interval("a", "resource:shared-gpu", @now - 2_000, @now - 1_000)

    initial =
      ResourceWindow.new(@now - 60_000)
      |> ResourceWindow.record_usage(usage_row("known", [known]), @now)

    for invalid <- [
          %{id: "legacy", backend_id: "a"},
          %{id: "malformed", local_resource_usage: %{"version" => 99}},
          usage_row("overflow", [known], false),
          usage_row("untimed", [%{known | "upstream_started_at" => nil}])
        ] do
      state = ResourceWindow.record_usage(initial, invalid, @now)
      snapshot = ResourceWindow.project(state, "resource:shared-gpu", @now)
      refute snapshot.complete?
      assert OnPrem.resource_window(@hardware, snapshot) == :unknown
    end

    no_local = ResourceWindow.record_usage(initial, usage_row("cloud-only", []), @now)
    assert ResourceWindow.project(no_local, "resource:shared-gpu", @now).complete?
  end
end
