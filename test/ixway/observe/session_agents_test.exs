defmodule Ixway.Observe.SessionAgentsTest do
  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Observe.{Agent, ContentBlock, SessionAgents, ToolCall}
  alias Ixway.Repo

  setup_all do
    %{snapshot: Ixway.TreeSnapshot.build(store_content: true)}
  end

  setup %{snapshot: snapshot} do
    %{session_id: Ixway.TreeSnapshot.restore(snapshot)}
  end

  defp spawn_calls(session_id) do
    Repo.all(
      from t in ToolCall,
        left_join: cb in ContentBlock,
        on: cb.hash == t.use_block_hash,
        where: t.session_id == ^session_id and not is_nil(t.spawned_agent_id),
        select: %{
          parent: type(t.agent_id, Ecto.UUID),
          child: type(t.spawned_agent_id, Ecto.UUID),
          content: cb.content
        }
    )
  end

  defp spawn_hashes(session_id),
    do:
      Repo.all(
        from t in ToolCall,
          where: t.session_id == ^session_id and not is_nil(t.spawned_agent_id),
          select: t.use_block_hash
      )

  describe "roster/1 on the recorded Claude Code session" do
    test "the main agent leads, and each spawned agent sits under its spawning call's agent",
         %{session_id: session_id} do
      roster = SessionAgents.roster(session_id)
      spawns = spawn_calls(session_id)
      assert spawns != [], "the corpus spawns no subagent — the assertions below are vacuous"

      assert [%{kind: "main", depth: 0, parent_id: nil, label: "main"} | _] = roster
      by_id = Map.new(roster, &{&1.id, &1})
      position = roster |> Enum.with_index() |> Map.new(fn {m, i} -> {m.id, i} end)

      for %{parent: parent, child: child} <- spawns do
        member = Map.fetch!(by_id, child)
        assert member.parent_id == parent
        assert member.depth == by_id[parent].depth + 1
        # Tree order: a child is listed after its parent.
        assert position[child] > position[parent]
      end

      assert length(roster) ==
               Repo.aggregate(from(a in Agent, where: a.session_id == ^session_id), :count)
    end

    test "a spawned agent is titled with the description its spawn call stated",
         %{session_id: session_id} do
      spawns = spawn_calls(session_id)

      assert Enum.any?(spawns, &is_binary(Jason.decode!(&1.content)["input"]["description"])),
             "no spawn call in the corpus states a description — the assertions below are vacuous"

      for %{child: child, content: content} <- spawns do
        %{"input" => input} = Jason.decode!(content)
        member = Enum.find(SessionAgents.roster(session_id), &(&1.id == child))

        assert member.title == input["description"]
        assert member.subagent_type == input["subagent_type"]
        assert member.label == input["description"]

        # The goal is the brief the call stated, whitespace-collapsed and cut
        # at its opening, never anything the call did not say.
        brief = input["prompt"] |> String.split() |> Enum.join(" ")
        assert is_binary(member.goal)
        assert String.starts_with?(brief, String.trim_trailing(member.goal, "…"))
        assert String.length(member.goal) <= 600
      end
    end

    test "each agent is named by the model that served most of its requests",
         %{session_id: session_id} do
      expected =
        Repo.all(
          from r in "gateway_requests",
            where: not is_nil(r.derived_agent_id) and not is_nil(r.resolved_model),
            group_by: [r.derived_agent_id, r.resolved_model],
            select: {type(r.derived_agent_id, Ecto.UUID), r.resolved_model, count()}
        )
        |> Enum.group_by(&elem(&1, 0))
        |> Map.new(fn {id, rows} -> {id, rows |> Enum.max_by(&elem(&1, 2)) |> elem(1)} end)

      assert expected != %{}

      roster = Map.new(SessionAgents.roster(session_id), &{&1.id, &1.model})

      for {agent_id, model} <- expected do
        assert Map.fetch!(roster, agent_id) == model
      end
    end

    test "with capture off, the title and goal are what the spawn call asked for, read in memory",
         %{session_id: session_id} do
      spawns = spawn_calls(session_id)
      hashes = spawn_hashes(session_id)

      assert Repo.exists?(
               from cb in ContentBlock,
                 where: cb.hash in ^hashes and fragment("jsonb_exists(?, 'text')", cb.tool_asked)
             ),
             "no spawn call kept its asked-for text — the assertions below are vacuous"

      Repo.update_all(from(cb in ContentBlock, where: cb.hash in ^hashes),
        set: [content: nil, content_omitted: true]
      )

      roster = SessionAgents.roster(session_id)

      for %{child: child, content: content} <- spawns do
        %{"input" => input} = Jason.decode!(content)
        member = Enum.find(roster, &(&1.id == child))

        assert member.title == input["description"]
        assert member.subagent_type == input["subagent_type"]
        brief = input["prompt"] |> String.split() |> Enum.join(" ")
        assert String.starts_with?(brief, String.trim_trailing(member.goal, "…"))
      end
    end

    test "with the spawn call's content and asked-for text gone, the agent is named by its type and nothing is invented",
         %{session_id: session_id} do
      hashes = spawn_hashes(session_id)

      Repo.update_all(from(cb in ContentBlock, where: cb.hash in ^hashes),
        set: [content: nil, tool_asked: %{"v" => 2, "facts" => %{}, "forgotten" => true}]
      )

      child_ids = spawn_calls(session_id) |> Enum.map(& &1.child) |> Enum.uniq()
      assert child_ids != []
      roster = Map.new(SessionAgents.roster(session_id), &{&1.id, &1})

      for child <- child_ids do
        member = Map.fetch!(roster, child)
        assert member.title == nil
        assert member.goal == nil
        assert member.label == (member.subagent_type || member.kind)
      end
    end

    test "with capture off, the type is the spawning call's stored invocation",
         %{session_id: session_id} do
      [%{child: child} | _] = spawn_calls(session_id)

      hashes =
        Repo.all(
          from t in ToolCall,
            where: t.session_id == ^session_id and not is_nil(t.spawned_agent_id),
            select: t.use_block_hash
        )

      # Nothing read in memory either: the type comes from the invocation.
      Repo.update_all(from(cb in ContentBlock, where: cb.hash in ^hashes),
        set: [content: nil, tool_asked: nil]
      )

      Repo.update_all(
        from(t in ToolCall, where: type(t.spawned_agent_id, Ecto.UUID) == ^child),
        set: [invoked_kind: "agent_type", invoked_name: "feature-dev:code-reviewer"]
      )

      member = Enum.find(SessionAgents.roster(session_id), &(&1.id == child))
      assert member.subagent_type == "feature-dev:code-reviewer"
      assert member.label == "feature-dev:code-reviewer"
    end

    test "a stored invocation of another kind names no type", %{session_id: session_id} do
      [%{child: child} | _] = spawn_calls(session_id)

      Repo.update_all(
        from(cb in ContentBlock, where: cb.content != ^"" and not is_nil(cb.content)),
        set: [content: nil, tool_asked: nil]
      )

      Repo.update_all(
        from(t in ToolCall, where: type(t.spawned_agent_id, Ecto.UUID) == ^child),
        set: [invoked_kind: "skill", invoked_name: "line-stats"]
      )

      member = Enum.find(SessionAgents.roster(session_id), &(&1.id == child))
      assert member.subagent_type == nil
    end

    test "without a spawning call, the client's asserted parent places the agent",
         %{session_id: session_id} do
      [%{parent: parent, child: child} | _] = spawn_calls(session_id)

      Repo.update_all(from(t in ToolCall, where: t.session_id == ^session_id),
        set: [spawned_agent_id: nil]
      )

      # No spawning call on either side of the edge: the agent's own side is
      # the one the roster reads.
      Repo.update_all(from(a in Agent, where: a.id == ^child),
        set: [parent_agent_id: parent, spawning_tool_use_id: nil]
      )

      member = Enum.find(SessionAgents.roster(session_id), &(&1.id == child))
      assert member.parent_id == parent
      assert member.depth == 1
      assert member.title == nil
    end

    test "the roster puts an agent with a self-parent under the root", %{session_id: session_id} do
      [%{child: child} | _] = spawn_calls(session_id)

      Repo.update_all(from(t in ToolCall, where: t.spawned_agent_id == ^child),
        set: [spawned_agent_id: nil]
      )

      Repo.update_all(from(a in Agent, where: a.id == ^child),
        set: [parent_agent_id: child, spawning_tool_use_id: nil]
      )

      [root | members] = SessionAgents.roster(session_id)
      assert %{parent_id: nil, depth: 0} = root
      assert %{parent_id: parent_id, depth: 1} = Enum.find(members, &(&1.id == child))
      assert parent_id == root.id
    end
  end

  test "an unknown session has no cast" do
    assert SessionAgents.roster(Ecto.UUID.generate()) == []
  end

  describe "arrange_lanes/2" do
    test "lanes take the roster's order and its names; lanes it does not know follow, by kind" do
      roster = [
        %{id: "m", label: "main", depth: 0, model: "opus", title: nil, subagent_type: nil},
        %{
          id: "b",
          label: "Trace the flow",
          depth: 1,
          model: "sonnet",
          title: "Trace the flow",
          subagent_type: "Explore"
        },
        %{
          id: "a",
          label: "Explore",
          depth: 2,
          model: "sonnet",
          title: nil,
          subagent_type: "Explore"
        }
      ]

      lanes = [
        %{id: "a", kind: "subagent", requests: 3},
        %{id: nil, kind: "unattributed", requests: 9},
        %{id: "m", kind: "main", requests: 5},
        %{id: "b", kind: "subagent", requests: 2}
      ]

      arranged = SessionAgents.arrange_lanes(lanes, roster)

      assert Enum.map(arranged, & &1.id) == ["m", "b", "a", nil]

      assert Enum.map(arranged, & &1.label) == [
               "main",
               "Trace the flow",
               "Explore",
               "unattributed"
             ]

      assert Enum.map(arranged, & &1.depth) == [0, 1, 2, 0]
      assert Enum.map(arranged, & &1.requests) == [5, 2, 3, 9]
    end
  end
end
