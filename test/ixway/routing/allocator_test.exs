defmodule Ixway.Routing.AllocatorTest do
  use ExUnit.Case, async: true
  alias Ixway.Routing.Allocator

  test "a reduction retains capacity until the exact fence drained" do
    owners = Allocator.step(%{}, "a", report(nil, 0), 4, 1000)
    assert owners["a"]["held"] == 4
    owners = Allocator.step(owners, "b", report(nil, 0, 10), 4, 1001)
    assert owners["a"]["limit"] == 0
    assert owners["a"]["held"] == 4
    assert owners["b"]["held"] == 0
    stale = Allocator.step(owners, "a", report(1, 0), 4, 1002)
    assert stale["a"]["held"] == 4
    busy = Allocator.step(owners, "a", report(owners["a"]["revision"], 1), 4, 1002)
    assert busy["a"]["held"] == 4
    drained = Allocator.step(owners, "a", report(owners["a"]["revision"], 0), 4, 1003)
    assert drained["a"]["held"] + drained["b"]["held"] == 4
    assert drained["b"]["held"] == 4
  end

  test "lease expiry and node-name reuse do not reclaim an unreachable incarnation" do
    owners = Allocator.step(%{}, "host/old", report(nil, 0), 2, 0)
    owners = Allocator.step(owners, "host/new", report(nil, 0, 100), 2, 50_000)
    assert owners["host/old"]["held"] == 2
    assert owners["host/old"]["limit"] == 0
    assert owners["host/new"]["held"] == 0
  end

  test "deterministic demand changes and duplicate acknowledgements never oversubscribe" do
    final =
      Enum.reduce(1..500, %{}, fn n, owners ->
        id = "node-#{rem(n, 7)}"
        revision = get_in(owners, [id, "revision"])
        active = min(get_in(owners, [id, "limit"]) || 0, rem(n, 3))
        report = report(revision, active, rem(n * 11, 30))
        next = Allocator.step(owners, id, report, 19, n * 50)
        assert next == Allocator.step(owners, id, report, 19, n * 50)
        assert Enum.sum(Enum.map(next, fn {_, row} -> row["held"] end)) <= 19
        assert Enum.all?(next, fn {_, row} -> row["held"] >= row["limit"] end)
        next
      end)

    assert map_size(final) == 7
  end

  defp report(revision, active, queued \\ 0),
    do: %{"revision" => revision, "active" => active, "queued" => queued}
end
