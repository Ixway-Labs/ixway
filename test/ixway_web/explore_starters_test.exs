defmodule IxwayWeb.ExploreStartersTest do
  @moduledoc """
  Every question `/explore` offers has to be one the planner accepts.

  A starter names measures, dimensions and aggregations that live in
  `Ixway.Query.Model.Surface`, and nothing checks that when the module
  compiles. This does: rename `replay_overpay_usd`, drop `p95` from
  `ttft_ms`, or move a field off an entity's view, and the suite says which
  starter broke — rather than a reader clicking a link and being handed a
  problem list.
  """

  use ExUnit.Case, async: true

  alias Ixway.Org.Gate
  alias Ixway.Query.{Planner, Scope, Spec}
  alias IxwayWeb.ExploreStarters

  # The planner's own limits are settings the database owns; a starter is
  # wrong or right regardless of them, so they are passed explicitly here
  # and generously, and the person gate is opened so a starter that groups
  # by `user` is judged on its spec rather than on this repo's policy.
  @opts [
    max_window_days: 400,
    row_cap: 5_000,
    prose_visible: false,
    gate: %Gate{individual_level: true, min_group_size: 1, narratives: true}
  ]

  test "there are starters, in groups" do
    assert length(ExploreStarters.all()) > 8
    assert length(ExploreStarters.groups()) > 1

    assert Enum.map(ExploreStarters.by_group(), &elem(&1, 0)) == ExploreStarters.groups()
  end

  test "every starter has a unique id and a title" do
    ids = Enum.map(ExploreStarters.all(), & &1.id)
    assert ids == Enum.uniq(ids)

    for starter <- ExploreStarters.all() do
      assert starter.title != ""
      assert ExploreStarters.get(starter.id) == starter
    end
  end

  test "get/1 does not invent a starter" do
    refute ExploreStarters.get("no-such-starter")
  end

  test "every starter parses and plans" do
    scope = Scope.universal()

    for starter <- ExploreStarters.all() do
      assert {:ok, spec} = Spec.parse(starter.spec), "#{starter.id} does not parse"

      assert {:ok, _plan} = Planner.plan(spec, scope, @opts),
             "#{starter.id} does not plan: #{inspect(Planner.plan(spec, scope, @opts))}"
    end
  end
end
