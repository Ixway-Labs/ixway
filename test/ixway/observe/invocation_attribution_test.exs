defmodule Ixway.Observe.InvocationAttributionTest do
  @moduledoc """
  The ADR-0289 attribution rule over hand-built threads: the layouts are the
  ones live Claude Code and Codex traffic produces, including the skill-text
  message that opens a new turn after a model-invoked `Skill` call.
  """

  use Ixway.DataCase, async: true

  import Ecto.Query

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    InvocationAttribution,
    Message,
    MessageBlock,
    ToolCall,
    ToolCalls
  }

  describe "within one agent" do
    test "a model-invoked skill attributes the calls after its skill text" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant,
         [
           {:use, "skill1", "Skill", {"skill", "line-stats"}},
           {:use, "agent1", "Agent", {"agent_type", "Explore"}}
         ]},
        {:user, [{:result, "skill1"}, {:result, "agent1"}, {:skill_body, "line-stats"}]},
        {:assistant, [:thinking, {:use, "bash1", "Bash", nil}]},
        {:user, [{:result, "bash1"}]},
        {:user, [:text]},
        {:assistant, [{:use, "bash2", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "skill1") == {"skill", "line-stats", "self", "high"}
      # The Agent call sits after the Skill call in the same message.
      assert attr(session_id, "agent1") == {"skill", "line-stats", "turn", "medium"}
      assert attr(session_id, "bash1") == {"skill", "line-stats", "turn", "medium"}
      # A new human turn ends the activation.
      assert attr(session_id, "bash2") == nil
    end

    test "the Skill call's own name wins over the bare skill_body directory name" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "skill1", "Skill", {"skill", "plug:line-stats"}}]},
        {:user, [{:result, "skill1"}, {:skill_body, "line-stats"}]},
        {:assistant, [{:use, "bash1", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "bash1") == {"skill", "plug:line-stats", "turn", "medium"}
    end

    test "a typed command keeps its namespace and attributes later calls" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text, :text, {:command, "plug:line-stats"}, {:skill_body, "line-stats"}]},
        {:assistant, [{:use, "bash1", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "bash1") == {"skill", "plug:line-stats", "turn", "medium"}
    end

    test "a Codex exec that read SKILL.md is self, and the next exec follows it" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "exec0", "exec", nil}]},
        {:assistant, [{:use, "exec1", "exec", {"skill", "line-stats"}}]},
        {:assistant, [{:use, "exec2", "exec", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "exec0") == nil
      assert attr(session_id, "exec1") == {"skill", "line-stats", "self", "high"}
      assert attr(session_id, "exec2") == {"skill", "line-stats", "turn", "medium"}
    end

    test "a workflow call attributes the later calls in its turn" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "wf1", "Workflow", {"workflow", "release"}}]},
        {:assistant, [{:use, "bash1", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "wf1") == {"workflow", "release", "self", "high"}
      assert attr(session_id, "bash1") == {"workflow", "release", "turn", "medium"}
    end

    test "a later skill replaces an earlier one within the turn" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "s1", "Skill", {"skill", "a"}}]},
        {:assistant, [{:use, "b1", "Bash", nil}]},
        {:assistant, [{:use, "s2", "Skill", {"skill", "b"}}]},
        {:assistant, [{:use, "b2", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "b1") == {"skill", "a", "turn", "medium"}
      assert attr(session_id, "b2") == {"skill", "b", "turn", "medium"}
    end

    test "attribute_turns scopes to the given turns" do
      %{session_id: session_id, main: main} = scene()

      %{turns: [first, second]} =
        thread(session_id, main, [
          {:user, [:text]},
          {:assistant, [{:use, "s1", "Skill", {"skill", "a"}}, {:use, "b1", "Bash", nil}]},
          {:user, [:text]},
          {:assistant, [{:use, "s2", "Skill", {"skill", "b"}}, {:use, "b2", "Bash", nil}]}
        ])

      assert InvocationAttribution.attribute_turns(main, [second]) == 2
      assert attr(session_id, "b1") == nil
      assert attr(session_id, "b2") == {"skill", "b", "turn", "medium"}

      assert InvocationAttribution.attribute_turns(main, [first, nil]) == 2
      assert attr(session_id, "b1") == {"skill", "a", "turn", "medium"}
    end

    test "tool-free opening messages need no SQL and their skill still applies to later calls" do
      %{session_id: session, main: main} = scene()

      %{messages: [opening, skill, later]} =
        thread(session, main, [
          {:user, [:text]},
          {:user, [{:skill_body, "line-stats"}]},
          {:assistant, []}
        ])

      assert skill.turn_id == skill.id
      rows = Enum.map([opening, skill], &%{id: &1.id, turn_id: &1.turn_id, blocks: []})
      handler = make_ref()
      :ok = :telemetry.attach(handler, [:ixway, :repo, :query], &__MODULE__.note_query/4, self())

      try do
        assert :ok = ToolCalls.absorb(rows, main, session)
        refute_received :absorb_query
      after
        :telemetry.detach(handler)
      end

      hash = block_hash({:use, "run", "Bash", nil})

      Repo.insert_all(MessageBlock, [
        %{message_id: later.id, position: 0, block_hash: hash, prefix_visible: true}
      ])

      use_block = %{hash: hash, tool: %{use_id: "run", name: "Bash", prompt_sha256s: []}}

      assert :ok =
               ToolCalls.absorb(
                 [%{id: later.id, turn_id: later.turn_id, blocks: [use_block]}],
                 main,
                 session
               )

      assert attr(session, "run") == {"skill", "line-stats", "turn", "medium"}
    end

    test "absorb attributes the turns of the rows it is given" do
      %{session_id: session_id, main: main} = scene()

      %{messages: [_, asst]} =
        thread(session_id, main, [
          {:user, [:text]},
          {:assistant, [{:use, "s1", "Skill", {"skill", "a"}}, {:use, "b1", "Bash", nil}]}
        ])

      assert attr(session_id, "b1") == nil

      assert :ok =
               ToolCalls.absorb(
                 [%{id: asst.id, turn_id: asst.turn_id, blocks: []}],
                 main,
                 session_id
               )

      assert attr(session_id, "b1") == {"skill", "a", "turn", "medium"}
    end
  end

  describe "across spawn edges" do
    test "a typed subagent's calls carry its type, by edge confidence" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant,
         [
           {:use, "spawn1", "Agent", {"agent_type", "Explore"}},
           {:use, "spawn2", "Agent", {"agent_type", "Plan"}}
         ]}
      ])

      verified = agent(session_id, "sub-v", "spawn1", "verified")
      temporal = agent(session_id, "sub-t", "spawn2", "temporal")
      thread(session_id, verified, [{:user, [:text]}, {:assistant, [{:use, "v1", "Bash", nil}]}])
      thread(session_id, temporal, [{:user, [:text]}, {:assistant, [{:use, "t1", "Bash", nil}]}])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "v1") == {"agent_type", "Explore", "spawn", "high"}
      assert attr(session_id, "t1") == {"agent_type", "Plan", "spawn", "low"}
    end

    test "an untyped subagent under a skill inherits it, capped by the edge" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "s1", "Skill", {"skill", "line-stats"}}]},
        {:assistant, [{:use, "spawn1", "Agent", nil}]}
      ])

      child = agent(session_id, "sub", "spawn1", "inferred")
      thread(session_id, child, [{:user, [:text]}, {:assistant, [{:use, "c1", "Bash", nil}]}])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "c1") == {"skill", "line-stats", "spawn", "medium"}
    end

    test "a subagent's own activation wins over inheritance" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "s1", "Skill", {"skill", "outer"}}]},
        {:assistant, [{:use, "spawn1", "Agent", nil}]}
      ])

      child = agent(session_id, "sub", "spawn1", "verified")

      thread(session_id, child, [
        {:user, [:text]},
        {:assistant, [{:use, "c0", "Bash", nil}]},
        {:assistant, [{:use, "cs", "Skill", {"skill", "inner"}}]},
        {:assistant, [{:use, "c1", "Bash", nil}]}
      ])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "c0") == {"skill", "outer", "spawn", "medium"}
      assert attr(session_id, "cs") == {"skill", "inner", "self", "high"}
      assert attr(session_id, "c1") == {"skill", "inner", "turn", "medium"}
    end

    test "nested subagents inherit through each edge" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "spawn1", "Agent", {"agent_type", "Explore"}}]}
      ])

      mid = agent(session_id, "mid", "spawn1", "verified")

      thread(session_id, mid, [
        {:user, [:text]},
        {:assistant, [{:use, "spawn2", "Agent", nil}]}
      ])

      leaf = agent(session_id, "leaf", "spawn2", "inferred")
      thread(session_id, leaf, [{:user, [:text]}, {:assistant, [{:use, "l1", "Bash", nil}]}])

      InvocationAttribution.recompute_session(session_id)

      assert attr(session_id, "spawn2") == {"agent_type", "Explore", "spawn", "high"}
      assert attr(session_id, "l1") == {"agent_type", "Explore", "spawn", "medium"}
    end

    test "a late spawn link updates the children" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "spawn1", "Agent", {"agent_type", "Explore"}}]}
      ])

      child = agent(session_id, "sub", nil, nil)
      thread(session_id, child, [{:user, [:text]}, {:assistant, [{:use, "c1", "Bash", nil}]}])

      InvocationAttribution.recompute_session(session_id)
      assert attr(session_id, "c1") == nil

      Repo.update_all(from(a in Agent, where: a.id == ^child),
        set: [spawning_tool_use_id: "spawn1", spawn_confidence: "verified"]
      )

      assert InvocationAttribution.inherit(session_id) == 1
      assert attr(session_id, "c1") == {"agent_type", "Explore", "spawn", "high"}
    end

    test "an inherited value is not wiped by the within-agent pass" do
      %{session_id: session_id, main: main} = scene()

      thread(session_id, main, [
        {:user, [:text]},
        {:assistant, [{:use, "spawn1", "Agent", {"agent_type", "Explore"}}]}
      ])

      child = agent(session_id, "sub", "spawn1", "verified")

      %{turns: turns} =
        thread(session_id, child, [{:user, [:text]}, {:assistant, [{:use, "c1", "Bash", nil}]}])

      InvocationAttribution.recompute_session(session_id)
      assert InvocationAttribution.attribute_turns(child, turns) == 0
      assert attr(session_id, "c1") == {"agent_type", "Explore", "spawn", "high"}
    end
  end

  test "a second run changes nothing" do
    %{session_id: session_id, main: main} = scene()

    thread(session_id, main, [
      {:user, [:text]},
      {:assistant, [{:use, "s1", "Skill", {"skill", "line-stats"}}]},
      {:assistant, [{:use, "spawn1", "Agent", nil}]}
    ])

    child = agent(session_id, "sub", "spawn1", "verified")
    thread(session_id, child, [{:user, [:text]}, {:assistant, [{:use, "c1", "Bash", nil}]}])

    assert InvocationAttribution.recompute_session(session_id) > 0
    assert attr(session_id, "c1") == {"skill", "line-stats", "spawn", "medium"}
    assert InvocationAttribution.recompute_session(session_id) == 0
    assert InvocationAttribution.inherit(session_id) == 0
  end

  # -- fixtures ---------------------------------------------------------------

  defp scene do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        source: "test",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    %{session_id: session_id, main: agent(session_id, "main", nil, nil)}
  end

  defp agent(session_id, key, spawning_tool_use_id, confidence) do
    id = Ecto.UUID.generate()
    now = DateTime.utc_now()

    Repo.insert_all(Agent, [
      %{
        id: id,
        session_id: session_id,
        agent_key: key,
        kind: if(key == "main", do: "main", else: "subagent"),
        spawning_tool_use_id: spawning_tool_use_id,
        spawn_confidence: confidence,
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    id
  end

  @doc false
  def note_query(_event, _measurements, _metadata, pid) do
    if self() == pid, do: send(pid, :absorb_query)
  end

  # Inserts messages in order. A user message with any block that is not a
  # tool_result is a turn boundary, as in accretion.
  defp thread(session_id, agent_id, specs) do
    now = DateTime.utc_now()

    {messages, _turn} =
      specs
      |> Enum.with_index()
      |> Enum.map_reduce(nil, fn {{role, blocks}, seq}, turn ->
        id = Ecto.UUID.generate()
        boundary? = role == :user and Enum.any?(blocks, &(not match?({:result, _}, &1)))
        turn = if boundary?, do: id, else: turn

        message = %{
          id: id,
          agent_id: agent_id,
          identity: :crypto.strong_rand_bytes(32),
          role: Atom.to_string(role),
          seq: seq,
          turn_id: turn,
          turn_boundary: boundary?,
          inserted_at: now
        }

        {{message, blocks}, turn}
      end)

    Repo.insert_all(Message, Enum.map(messages, &elem(&1, 0)))

    for {message, blocks} <- messages, {block, position} <- Enum.with_index(blocks) do
      hash = block_hash(block)

      Repo.insert_all(MessageBlock, [
        %{message_id: message.id, position: position, block_hash: hash, prefix_visible: true}
      ])

      link_call(block, session_id, agent_id, message, hash, now)
    end

    for {message, blocks} <- messages, {:result, use_id} <- blocks do
      Repo.update_all(
        from(t in ToolCall, where: t.session_id == ^session_id and t.tool_use_id == ^use_id),
        set: [result_message_id: message.id]
      )
    end

    %{
      messages: Enum.map(messages, &elem(&1, 0)),
      turns: messages |> Enum.map(&elem(&1, 0).turn_id) |> Enum.uniq()
    }
  end

  defp link_call({:use, use_id, name, invoked}, session_id, agent_id, message, hash, now) do
    {kind, invoked_name} = invoked || {nil, nil}

    Repo.insert_all(ToolCall, [
      %{
        id: Ecto.UUID.generate(),
        session_id: session_id,
        agent_id: agent_id,
        tool_use_id: use_id,
        tool_name: name,
        use_message_id: message.id,
        use_block_hash: hash,
        invoked_kind: kind,
        invoked_name: invoked_name,
        inserted_at: now,
        updated_at: now
      }
    ])
  end

  defp link_call(_block, _session_id, _agent_id, _message, _hash, _now), do: :ok

  defp block_hash(block) do
    {type, marker, name} =
      case block do
        :text -> {"text", nil, nil}
        :thinking -> {"thinking", nil, nil}
        {:command, name} -> {"text", "command", name}
        {:skill_body, name} -> {"text", "skill_body", name}
        {:result, _id} -> {"tool_result", nil, nil}
        {:use, _id, _name, _invoked} -> {"tool_use", nil, nil}
      end

    hash = :crypto.strong_rand_bytes(32)

    Repo.insert_all(ContentBlock, [
      %{
        hash: hash,
        block_hash_version: 1,
        block_type: type,
        section: "messages",
        role: "user",
        char_len: 1,
        byte_len: 1,
        content_omitted: true,
        invoked_kind: marker,
        invoked_name: name,
        first_seen_at: DateTime.utc_now()
      }
    ])

    hash
  end

  defp attr(session_id, use_id) do
    row =
      Repo.one!(
        from t in ToolCall,
          where: t.session_id == ^session_id and t.tool_use_id == ^use_id,
          select:
            {t.attributed_kind, t.attributed_name, t.attributed_source, t.attributed_confidence}
      )

    if row == {nil, nil, nil, nil}, do: nil, else: row
  end
end
