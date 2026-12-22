defmodule Ixway.Org.SpendMapTest do
  @moduledoc """
  The Workforce spend map over the seeded org: every request lands in one
  block, one group per split and one session, each level sums to the one
  above it, and the gate's withheld blocks are never broken down.
  """

  use Ixway.DataCase, async: true, group: :org_fixture

  alias Ixway.Observe.Extract.TurnInsight
  alias Ixway.Observe.Session
  alias Ixway.Org
  alias Ixway.Org.{Gate, SpendMap}
  alias Ixway.Query.Filter
  alias Ixway.Repo
  alias Ixway.WorkforceCorpus

  setup do
    %{corpus: WorkforceCorpus.seed()}
  end

  defp filter(leaves) do
    Enum.reduce(leaves, Filter.new(:requests), &Filter.put(&2, &1))
    |> Map.put(:time_range, %{window: :day, from: nil, to: nil})
  end

  defp read(leaves, gate \\ %Gate{}) do
    filter = filter(leaves)
    SpendMap.read(filter, Org.spend(filter, []), gate)
  end

  defp block(map, key), do: Enum.find(map.blocks, &(&1.key == key))
  defp cost(figure), do: Decimal.to_string(figure.cost_usd)
  defp sum(figures), do: figures |> Enum.map(& &1.requests) |> Enum.sum()

  describe "the org level" do
    test "blocks are the Who table's children and sum to the total", %{corpus: c} do
      map = read([])

      assert map.measure == :cost
      assert map.total.requests == 7
      assert cost(map.total) == "0.70"
      assert sum(map.blocks) == 7

      # Ann and her agent sit in Platform, Bob in Engineering: one block.
      eng = block(map, {:unit, c.engineering.id})
      assert eng.label == "Engineering"
      assert eng.requests == 4
      assert block(map, {:principal, c.shared_principal.id}).requests == 1
      assert block(map, :unattributed).requests == 2

      # The blocks agree with `Org.spend/2`, which the table beside the map reads.
      level = Org.spend(filter([]), [])
      [eng_node] = level.units
      assert eng.requests == eng_node.totals.requests
    end

    test "every split partitions its block, and leaves partition their group", %{corpus: c} do
      eng = block(read([]), {:unit, c.engineering.id})

      for split <- SpendMap.splits() do
        groups = eng.splits[split]
        assert sum(groups) == eng.requests, "#{split} does not sum to its block"

        for group <- groups do
          assert sum(group.leaves) + ((group.more && group.more.requests) || 0) == group.requests
        end
      end
    end

    test "the activity split is the activity panel's rule, residuals included", %{corpus: c} do
      eng = block(read([]), {:unit, c.engineering.id})

      assert Map.new(eng.splits.activity, &{&1.key, &1.requests}) ==
               %{"implement" => 2, "explore" => 1, "unplaced" => 1}

      implement = Enum.find(eng.splits.activity, &(&1.key == "implement"))

      assert Enum.sort(Enum.map(implement.leaves, & &1.session_id)) ==
               Enum.sort([c.sessions.s1.id, c.sessions.s2.id])
    end

    test "a session that committed is shipped, and its repository fills the split",
         %{corpus: c} do
      map = read([])
      eng = block(map, {:unit, c.engineering.id})
      leaves = for g <- eng.splits.activity, l <- g.leaves, do: l

      assert Enum.find(leaves, &(&1.session_id == c.sessions.s1.id)).shipped?
      refute Enum.find(leaves, &(&1.session_id == c.sessions.s2.id)).shipped?
      assert_in_delta eng.shipped_value, 0.2, 1.0e-9
      assert eng.outputs == %{"commit" => 1}

      # No label names a repository, so s1's commit does, for both its requests.
      assert Map.new(eng.splits.repository, &{&1.key, &1.requests}) ==
               %{"github.com/example/app" => 2, "none" => 2}

      assert map.sessions[c.sessions.s1.id].outputs == %{"commit" => 1}
      assert map.sessions[c.sessions.s1.id].purpose == nil
      assert map.sessions[c.sessions.s2.id].purpose == "Ship the checkout page"

      assert map.sessions[c.sessions.s2.id].narrative ==
               "The narrative of Ship the checkout page"
    end

    test "a labeled repository wins over the session's outputs", %{corpus: c} do
      Repo.update_all(
        from(ti in TurnInsight, where: ti.activity == "explore"),
        set: [work_context: %{"contexts" => [%{"repository" => "github.com/example/docs"}]}]
      )

      eng = block(read([]), {:unit, c.engineering.id})

      assert Map.new(eng.splits.repository, &{&1.key, &1.requests}) ==
               %{"github.com/example/app" => 1, "github.com/example/docs" => 1, "none" => 2}
    end

    test "the harness split reads the session, unknown when it has none", %{corpus: c} do
      Repo.update_all(from(s in Session, where: s.id == ^c.sessions.s1.id),
        set: [harness: "claude_code"]
      )

      eng = block(read([]), {:unit, c.engineering.id})

      assert Map.new(eng.splits.harness, &{&1.key, &1.requests}) ==
               %{"claude_code" => 2, "unknown" => 2}
    end
  end

  describe "a unit level" do
    test "blocks are the child units and the direct members", %{corpus: c} do
      map = read([{:org_unit, :eq, c.engineering.id}])

      assert map.total.requests == 4
      assert block(map, {:unit, c.platform.id}).requests == 3
      assert block(map, {:principal, c.bob.id}).requests == 1
      assert block(map, :unattributed) == nil
    end
  end

  describe "the gate" do
    test "people the gate withholds become one block with no breakdown", %{corpus: c} do
      gate = %Gate{individual_level: false}
      map = read([{:org_unit, :eq, c.engineering.id}], gate)

      withheld = block(map, :suppressed)
      assert withheld.withheld?
      assert withheld.label == "1 person not shown"
      assert withheld.splits == %{}
      assert block(map, {:principal, c.bob.id}) == nil
      assert sum(map.blocks) == 4
    end

    test "a unit under the floor folds, and its sessions are not cells", %{corpus: c} do
      # Platform has two active members; Engineering, holding it, has three.
      gate = %Gate{min_group_size: 3}

      assert %{withheld?: false} = block(read([], gate), {:unit, c.engineering.id})

      map = read([{:org_unit, :eq, c.engineering.id}], gate)
      folded = block(map, :folded)
      assert folded.label == "1 unit below the floor of 3"
      assert folded.requests == 3
      assert folded.splits == %{}
      refute Enum.any?(Map.keys(map.sessions), &(&1 == c.sessions.s1.id))
    end
  end

  test "a person level has no children to map", %{corpus: c} do
    assert read([{:principal, :eq, c.ann.id}]) == SpendMap.empty()
  end
end
