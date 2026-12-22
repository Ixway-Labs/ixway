defmodule Ixway.Observe.SpawnLinkingTest do
  @moduledoc """
  The spawn evidence ladder, over a synthetic scene rather than the corpus.

  It is synthetic on purpose and the corpus half in `Ixway.Observe.ToolCallsTest`
  says why: the fixture redaction scrambles the Agent call's brief and the
  child's opening text *independently*, so hash equality can never hold there
  and the corpus can only ever exercise the temporal fallback. Here the two
  are made to agree, disagree, or overlap — which is the only way to see the
  three tiers apart.

  `async: false`: the harness vocabulary is `Application` env, and a module
  that rewrites it cannot run beside one that derives a corpus with `Agent`
  and `Task` calls in it.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    Message,
    MessageBlock,
    SessionAgents,
    ToolCall,
    ToolCalls
  }

  describe "the evidence ladder" do
    test "a call whose brief hash matches the child's opening text links verified" do
      brief = "Research the flame graph literature and report back."
      %{session_id: session_id, call: call, subagents: [subagent]} = seed_spawn(briefs: [brief])

      :ok = ToolCalls.link_spawns(session_id)

      linked = Repo.get!(Agent, subagent.id)
      assert linked.spawning_tool_use_id == call.tool_use_id
      assert linked.spawn_method == "prompt_sha256"
      assert linked.spawn_confidence == "verified"

      assert Repo.get!(ToolCall, call.id).spawned_agent_id == subagent.id
    end

    test "a brief wrapped in a persona links inferred, where equality cannot" do
      # The normal case for a harness that builds the child's opening message
      # from the brief rather than sending it verbatim: hash equality is
      # impossible, and it is not evidence of absence (ADR-0113).
      brief = "find where the flame graph is built"

      %{session_id: session_id, call: call, subagents: [subagent]} =
        seed_spawn(
          briefs: [brief],
          children: ["You are repository-scout.\n\nObjective: #{brief}\n\nCite sources."],
          store_content: true
        )

      :ok = ToolCalls.link_spawns(session_id)

      linked = Repo.get!(Agent, subagent.id)
      assert linked.spawning_tool_use_id == call.tool_use_id
      assert linked.spawn_method == "brief_contained"
      assert linked.spawn_confidence == "inferred"
    end

    test "containment declines where no content was retained, rather than guessing" do
      brief = "find where the flame graph is built"

      %{session_id: session_id, subagents: [subagent]} =
        seed_spawn(
          briefs: [brief],
          children: ["You are repository-scout.\n\nObjective: #{brief}"],
          store_content: false
        )

      :ok = ToolCalls.link_spawns(session_id)

      # One call and one child, so the positional tier still pairs them — but
      # on `accretion_order`, not on evidence the deployment does not hold.
      linked = Repo.get!(Agent, subagent.id)
      assert linked.spawn_method == "accretion_order"
      assert linked.spawn_confidence == "temporal"
    end

    test "a mismatched brief falls back to the temporal pairing" do
      %{session_id: session_id, call: call, subagents: [subagent]} =
        seed_spawn(briefs: ["the brief the parent sent"], children: ["something else entirely"])

      :ok = ToolCalls.link_spawns(session_id)

      linked = Repo.get!(Agent, subagent.id)
      assert linked.spawning_tool_use_id == call.tool_use_id
      assert linked.spawn_method == "accretion_order"
      assert linked.spawn_confidence == "temporal"
    end
  end

  describe "a fan-out spawn" do
    test "one delegate call of three tasks links all three children, verified" do
      briefs = ["inspect the router", "inspect the plug", "inspect the ledger"]

      %{session_id: session_id, call: call, subagents: subagents} =
        seed_spawn(
          briefs: briefs,
          tool_name: "delegate",
          input: %{"tasks" => Enum.map(briefs, &%{"definition_id" => "scout", "objective" => &1})}
        )

      :ok = ToolCalls.link_spawns(session_id)

      linked = Enum.map(subagents, &Repo.get!(Agent, &1.id))

      assert Enum.map(linked, & &1.spawning_tool_use_id) == List.duplicate(call.tool_use_id, 3)
      assert Enum.map(linked, & &1.spawn_confidence) == List.duplicate("verified", 3)

      # The call side names the first child linked and the agent side is the
      # authority, so the audit must not read this as a broken edge.
      assert Repo.get!(ToolCall, call.id).spawned_agent_id in Enum.map(subagents, & &1.id)
      assert ToolCalls.pairing_findings(nil) == []
    end

    # Two delegate calls of three tasks each. The parent's history carries a
    # spawn call only once its children have finished, so the second batch of
    # children derives before their own call exists. The positional tier used
    # to hand them, one per pass, to the first call, which already had three
    # evidenced children: on a live Lemieux session all six scouts filed under
    # the first call.
    test "a second delegate's children wait for their own call instead of borrowing the first's" do
      persona = &"You are repository-scout.\n\nObjective: #{&1}\n\nCite sources."
      first = ["inspect the router", "inspect the plug", "inspect the ledger"]
      second = ["inspect the writer", "inspect the queues", "inspect the replay"]

      %{session_id: session_id, main_id: main_id, call: call_a, subagents: batch_a} =
        seed_spawn(
          briefs: first,
          children: Enum.map(first, persona),
          tool_name: "delegate",
          input: tasks(first),
          store_content: true
        )

      :ok = ToolCalls.link_spawns(session_id)

      batch_b = seed_children(session_id, Enum.map(second, persona), true, 10)

      # Their call is not in the parent's history yet: they stay unlinked, on
      # any number of passes.
      for _pass <- 1..3, do: :ok = ToolCalls.link_spawns(session_id)
      assert Enum.map(batch_b, &Repo.get!(Agent, &1.id).spawning_tool_use_id) == [nil, nil, nil]

      call_b =
        seed_call(session_id, main_id,
          briefs: second,
          tool_name: "delegate",
          input: tasks(second),
          store_content: true,
          tool_use_id: "toolu_spawn_test_b"
        )

      :ok = ToolCalls.link_spawns(session_id)

      assert Enum.map(batch_a, &Repo.get!(Agent, &1.id).spawning_tool_use_id) ==
               List.duplicate(call_a.tool_use_id, 3)

      linked_b = Enum.map(batch_b, &Repo.get!(Agent, &1.id))

      assert Enum.map(linked_b, & &1.spawning_tool_use_id) ==
               List.duplicate(call_b.tool_use_id, 3)

      assert Enum.map(linked_b, & &1.spawn_method) == List.duplicate("brief_contained", 3)
    end

    test "a positional link gives way when evidence for another call arrives" do
      # One call and one child that disagree, so the positional tier pairs
      # them; then the call the child's brief actually came from turns up.
      %{session_id: session_id, main_id: main_id, call: call_a, subagents: [child]} =
        seed_spawn(
          briefs: ["the brief the parent sent"],
          children: ["You are scout.\n\nObjective: trace the gateway"],
          store_content: true
        )

      :ok = ToolCalls.link_spawns(session_id)
      assert Repo.get!(Agent, child.id).spawn_method == "accretion_order"
      assert Repo.get!(ToolCall, call_a.id).spawned_agent_id == child.id

      call_b =
        seed_call(session_id, main_id,
          briefs: ["trace the gateway"],
          tool_name: "Task",
          input: %{"prompt" => "trace the gateway"},
          store_content: true,
          tool_use_id: "toolu_spawn_test_b"
        )

      :ok = ToolCalls.link_spawns(session_id)

      relinked = Repo.get!(Agent, child.id)
      assert relinked.spawning_tool_use_id == call_b.tool_use_id
      assert relinked.spawn_method == "brief_contained"
      # The call it was wrongly paired with no longer claims it.
      assert Repo.get!(ToolCall, call_a.id).spawned_agent_id == nil
      assert Repo.get!(ToolCall, call_b.id).spawned_agent_id == child.id
    end

    test "the roster names each delegate child for its own task, from the agent side" do
      persona = &"You are repository-scout.\n\nObjective: #{&1}\n\nCite sources."

      objectives = [
        "Scout 1: How does the gateway pick a backend? Use 3-6 reads.",
        "Scout 2: What does the writer do with a batch? Use 3-6 reads.",
        "Scout 3: Which Oban queues exist? Use 3-6 reads."
      ]

      %{session_id: session_id, subagents: children} =
        seed_spawn(
          briefs: objectives,
          children: objectives |> Enum.map(persona) |> Enum.reverse(),
          tool_name: "delegate",
          input: tasks(objectives),
          store_content: true
        )

      :ok = ToolCalls.link_spawns(session_id)

      by_id = Map.new(SessionAgents.roster(session_id), &{&1.id, &1})
      # The children were seeded in reverse task order, so a title taken by
      # position rather than from the child's own brief would come out wrong.
      expected = Enum.reverse(objectives)

      for {child, objective} <- Enum.zip(children, expected) do
        member = Map.fetch!(by_id, child.id)
        assert member.title == objective |> String.split("? ") |> hd() |> Kernel.<>("?")
        assert member.goal == objective
        assert member.subagent_type == "repository-scout"
        assert member.depth == 1
      end
    end

    test "a tool no shipped default names is not a spawn candidate" do
      %{session_id: session_id, subagents: [subagent]} =
        seed_spawn(briefs: ["anything"], tool_name: "handoff")

      :ok = ToolCalls.link_spawns(session_id)

      assert Repo.get!(Agent, subagent.id).spawning_tool_use_id == nil
    end
  end

  describe "the shipped vocabulary" do
    test "names both harnesses this release knows" do
      # Pinned, so dropping one is a visible change rather than a silent
      # regression in a harness's subagent lineage (ADR-0113's amendment).
      assert "Agent" in ToolCalls.spawn_tools()
      assert "Task" in ToolCalls.spawn_tools()
      assert "delegate" in ToolCalls.spawn_tools()

      assert "prompt" in ToolCalls.spawn_prompt_paths()
      assert "tasks[].objective" in ToolCalls.spawn_prompt_paths()
    end

    test "an operator override replaces the shipped list rather than extending it" do
      # The semantics `extract.call_tools` has, and what makes removing a
      # default possible — at the cost of an override having to restate the
      # names it still wants. A test, because the settings copy saying so is
      # not the same as it being true.
      configure(spawn_tools: ["handoff"])

      assert ToolCalls.spawn_tools() == ["handoff"]

      %{session_id: session_id, subagents: [subagent]} =
        seed_spawn(briefs: ["anything"], tool_name: "delegate")

      :ok = ToolCalls.link_spawns(session_id)

      assert Repo.get!(Agent, subagent.id).spawning_tool_use_id == nil
    end
  end

  describe "briefs_at/2" do
    test "reaches a nested field, an array fan-out, and nothing else" do
      input = %{
        "prompt" => "flat",
        "tasks" => [%{"objective" => "one"}, %{"objective" => "two"}, %{"other" => "skip"}],
        "nested" => %{"deep" => %{"brief" => "buried"}}
      }

      assert ToolCalls.briefs_at(input, "prompt") == ["flat"]
      assert ToolCalls.briefs_at(input, "tasks[].objective") == ["one", "two"]
      assert ToolCalls.briefs_at(input, "nested.deep.brief") == ["buried"]
      assert ToolCalls.briefs_at(input, "absent") == []
      assert ToolCalls.briefs_at(input, "tasks[].absent") == []
      # A path reaching a non-string is silence, not a stringified guess.
      assert ToolCalls.briefs_at(input, "tasks") == []
      assert ToolCalls.briefs_at(input, "nested") == []
    end
  end

  # Overrides the harness vocabulary for one test, and restores it after.
  defp configure(opts) do
    original = Application.get_env(:ixway, ToolCalls)

    # Only the keys a test names: `[]` reads as "the shipped default", so
    # blanking the other one would be indistinguishable from leaving it alone
    # and the test would not be saying what it means.
    Application.put_env(:ixway, ToolCalls, opts)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ixway, ToolCalls, original),
        else: Application.delete_env(:ixway, ToolCalls)
    end)

    :ok
  end

  # A minimal spawn scene: a session, a main agent carrying one spawn call, and
  # one subagent per child whose opening user message holds one text block.
  #
  # `briefs` are what the call states; `children` are those children's opening
  # texts, defaulting to the briefs verbatim so hash equality holds.
  # `store_content` decides whether the blocks keep their bytes, which is what
  # the containment tier needs and a no-capture deployment does not have.
  defp seed_spawn(opts) do
    briefs = Keyword.fetch!(opts, :briefs)
    children = Keyword.get(opts, :children, briefs)
    store? = Keyword.get(opts, :store_content, false)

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

    main_id = Ecto.UUID.generate()
    Repo.insert_all(Agent, [agent_row(main_id, session_id, nil, "main", now)])

    subagents = seed_children(session_id, children, store?, 0)
    call = seed_call(session_id, main_id, opts)

    %{session_id: session_id, main_id: main_id, call: call, subagents: subagents}
  end

  # One subagent per opening text, started a second apart from `offset`.
  defp seed_children(session_id, children, store?, offset) do
    now = DateTime.utc_now()

    for {child_text, i} <- Enum.with_index(children) do
      index = offset + i
      sub_id = Ecto.UUID.generate()

      Repo.insert_all(Agent, [
        agent_row(
          sub_id,
          session_id,
          "sub-#{index}",
          "subagent",
          DateTime.add(now, index + 1, :second)
        )
      ])

      seed_opening(sub_id, child_text, index, store?, now)
      %{id: sub_id}
    end
  end

  # One spawn call on the main agent: `briefs` are what it states.
  defp seed_call(session_id, main_id, opts) do
    briefs = Keyword.fetch!(opts, :briefs)
    tool_name = Keyword.get(opts, :tool_name, "Task")
    store? = Keyword.get(opts, :store_content, false)
    input = Keyword.get(opts, :input, %{"prompt" => List.first(briefs)})
    tool_use_id = Keyword.get(opts, :tool_use_id, "toolu_spawn_test")
    now = DateTime.utc_now()
    use_message_id = Ecto.UUID.generate()

    Repo.insert_all(Message, [
      %{
        id: use_message_id,
        agent_id: main_id,
        identity: :crypto.hash(:sha256, "spawn-test-use-#{tool_use_id}"),
        role: "assistant",
        seq: 1,
        turn_boundary: false,
        inserted_at: now
      }
    ])

    use_block = %{"type" => "tool_use", "id" => tool_use_id, "input" => input}
    encoded = Jason.encode!(use_block)
    use_hash = :crypto.hash(:sha256, "spawn-test-use-block-#{encoded}")

    Repo.insert_all(ContentBlock, [
      %{
        hash: use_hash,
        block_hash_version: 1,
        block_type: "tool_use",
        section: "messages",
        role: "assistant",
        char_len: String.length(encoded),
        byte_len: byte_size(encoded),
        content: if(store?, do: encoded),
        content_omitted: not store?,
        first_seen_at: now
      }
    ])

    call_id = Ecto.UUID.generate()

    Repo.insert_all(ToolCall, [
      %{
        id: call_id,
        session_id: session_id,
        agent_id: main_id,
        tool_use_id: tool_use_id,
        tool_name: tool_name,
        use_message_id: use_message_id,
        use_block_hash: use_hash,
        prompt_sha256s: Enum.map(briefs, &:crypto.hash(:sha256, &1)),
        inserted_at: now,
        updated_at: now
      }
    ])

    %{id: call_id, tool_use_id: tool_use_id}
  end

  defp tasks(objectives),
    do: %{
      "tasks" =>
        Enum.map(objectives, &%{"definition_id" => "repository-scout", "objective" => &1})
    }

  defp seed_opening(sub_id, child_text, index, store?, now) do
    encoded = Jason.encode!(%{"type" => "text", "text" => child_text})
    text_hash = :crypto.hash(:sha256, "spawn-test-text-#{index}-#{child_text}")

    Repo.insert_all(ContentBlock, [
      %{
        hash: text_hash,
        block_hash_version: 1,
        block_type: "text",
        section: "messages",
        role: "user",
        char_len: String.length(child_text),
        byte_len: byte_size(child_text),
        text_sha256: :crypto.hash(:sha256, child_text),
        content: if(store?, do: encoded),
        content_omitted: not store?,
        first_seen_at: now
      }
    ])

    opening_id = Ecto.UUID.generate()

    Repo.insert_all(Message, [
      %{
        id: opening_id,
        agent_id: sub_id,
        identity: :crypto.hash(:sha256, "spawn-test-opening-#{index}-#{child_text}"),
        role: "user",
        seq: 0,
        turn_boundary: true,
        inserted_at: now
      }
    ])

    Repo.insert_all(MessageBlock, [
      %{message_id: opening_id, position: 0, block_hash: text_hash, prefix_visible: true}
    ])
  end

  defp agent_row(id, session_id, key, kind, at) do
    %{
      id: id,
      session_id: session_id,
      agent_key: key,
      kind: kind,
      first_seen_at: at,
      last_seen_at: at,
      inserted_at: at,
      updated_at: at
    }
  end
end
