defmodule Ixway.Observe.SkillUsageSlashTest do
  @moduledoc """
  Skills started by a typed slash command. The threads are built by
  hand in the layouts Claude Code produces: a typed `/name` puts a `command`
  record and the injected skill text in the opening user message; a
  model-invoked `Skill` call gets its text in the message carrying its
  result. Attribution then runs as derivation would.
  """

  use Ixway.DataCase, async: true

  import Ecto.Query

  alias Ixway.Observe.{
    Agent,
    ContentBlock,
    InvocationAttribution,
    Message,
    MessageBlock,
    RequestRecord,
    SkillUsage,
    TokenAttribution,
    ToolCall
  }

  alias Ixway.Org.Mapping
  alias Ixway.Query.Filter

  @mapping Mapping.global([], [], [], [], %{})

  test "a slash-only start counts as an activation, placed by its message's request" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "bash1", "Bash", nil}]},
      {:user, [{:result, "bash1"}]},
      {:assistant, [{:use, "bash2", "Bash", nil}]}
    ])

    report = report()
    row = skill(report, "line-stats")

    assert row.activations == 1
    # The start is not a tool call; the calls after it are its follow-ons.
    assert row.calls == 2
    assert row.follow_ons == 2
    assert row.sessions == 1
    assert row.harnesses == ["claude_code"]
    assert row.first_at == ~U[2026-11-02 10:00:00.000000Z]
    assert row.skill_text_tokens == 100
    assert row.activation_tokens == 100

    assert report.totals.activations == 1
    assert timeline_total(report.timeline) == 1
    assert report.timeline.days == [~D[2026-11-02]]

    detail = SkillUsage.skill(filter(), "line-stats", mapping: @mapping)
    assert detail.skill.activations == 1
    assert [%{activations: 1, calls: 2}] = detail.sessions
    assert points(detail.timeline, "Activations") == [1]
    assert points(detail.timeline, "Tool calls") == [2]
  end

  test "a slash start with no tool call at all still lists the skill" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "summarize"}, {:skill_body, "summarize"}]},
      {:assistant, [:text]}
    ])

    row = skill(report(), "summarize")
    assert %{activations: 1, calls: 0, errors: 0, sessions: 1} = row
    assert SkillUsage.skill(filter(), "summarize", mapping: @mapping).skill.activations == 1
  end

  test "a slash start that also made a Skill call counts once" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "skill1", "Skill", {"skill", "line-stats"}}]},
      {:user, [{:result, "skill1"}, {:command, "line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "bash1", "Bash", nil}]}
    ])

    report = report()
    row = skill(report, "line-stats")

    assert row.activations == 1
    assert report.totals.activations == 1
    assert timeline_total(report.timeline) == 1
  end

  test "a model-invoked Skill call whose result carries a command record counts once" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [:text]},
      {:assistant, [{:use, "skill1", "Skill", {"skill", "line-stats"}}]},
      {:user, [{:result, "skill1"}, {:command, "line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "bash1", "Bash", nil}]}
    ])

    assert skill(report(), "line-stats").activations == 1
  end

  test "a built-in command injects no skill text and counts nothing" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "clear"}]},
      {:user, [{:command, "model"}, :text]},
      {:assistant, [{:use, "bash1", "Bash", nil}]}
    ])

    report = report()
    assert report.skills == []
    assert report.totals.activations == 0
    assert report.timeline == %{days: [], series: []}
  end

  test "skill text with no command record and no Skill call is not a start" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:skill_body, "line-stats"}]},
      {:assistant, [:text]}
    ])

    row = skill(report(), "line-stats")
    assert row.activations == 0
    assert row.skill_text_tokens == 100
  end

  test "a plugin skill keeps its namespace on its start, its calls and its text" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "plug:line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "bash1", "Bash", nil}]},
      {:user, [:text]},
      {:assistant, [{:use, "skill1", "Skill", {"skill", "plug:line-stats"}}]},
      {:user, [{:result, "skill1"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "bash2", "Bash", nil}]}
    ])

    report = report()

    # One row, under the namespaced name: no bare `line-stats` row for the text.
    assert Enum.map(report.skills, & &1.name) == ["plug:line-stats"]
    row = skill(report, "plug:line-stats")

    assert row.activations == 2
    assert row.calls == 3
    assert row.follow_ons == 2
    assert row.skill_text_tokens == 200
    assert row.activation_tokens == 200
  end

  test "a plugin slash start also made as a bare Skill call counts once" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "plug:line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [{:use, "skill1", "Skill", {"skill", "line-stats"}}]}
    ])

    report = report()
    assert report.totals.activations == 1
  end

  test "a window that excludes the carrying request drops the start" do
    %{session_id: session, main: main} = scene()

    thread(session, main, [
      {:user, [{:command, "line-stats"}, {:skill_body, "line-stats"}]},
      {:assistant, [:text]}
    ])

    filter =
      Filter.new(:requests)
      |> Map.put(:time_range, %{
        window: nil,
        from: ~U[2000-01-01 00:00:00Z],
        to: ~U[2000-01-02 00:00:00Z]
      })

    assert %{skills: [], totals: %{activations: 0}} = SkillUsage.report(filter, mapping: @mapping)
  end

  # -- fixtures ---------------------------------------------------------------

  defp filter, do: %Filter{Filter.new(:requests) | time_range: %{window: :all}}

  defp report, do: SkillUsage.report(filter(), mapping: @mapping)

  defp skill(report, name), do: Enum.find(report.skills, &(&1.name == name))

  defp points(%{series: series}, name), do: Enum.find(series, &(&1.name == name)).points

  defp timeline_total(%{series: series}), do: series |> Enum.flat_map(& &1.points) |> Enum.sum()

  defp scene do
    now = DateTime.utc_now()
    session_id = Ecto.UUID.generate()

    Repo.insert_all("sessions", [
      %{
        id: Ecto.UUID.dump!(session_id),
        source: "test",
        harness: "claude_code",
        started_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    main = Ecto.UUID.generate()

    Repo.insert_all(Agent, [
      %{
        id: main,
        session_id: session_id,
        agent_key: "main",
        kind: "main",
        first_seen_at: now,
        last_seen_at: now,
        inserted_at: now,
        updated_at: now
      }
    ])

    %{session_id: session_id, main: main}
  end

  # Messages in order, each first carried by its own request one minute
  # after the last. A user message with any block that is not a tool_result
  # opens a turn, as in accretion. Skill text is attributed 100 input tokens
  # on the request that first carried it.
  defp thread(session_id, agent_id, specs) do
    now = DateTime.utc_now()

    {messages, _turn} =
      specs
      |> Enum.with_index()
      |> Enum.map_reduce(nil, fn {{role, blocks}, seq}, turn ->
        id = Ecto.UUID.generate()
        boundary? = role == :user and Enum.any?(blocks, &(not match?({:result, _}, &1)))
        turn = if boundary?, do: id, else: turn
        request = request!(DateTime.add(~U[2026-11-02 10:00:00.000000Z], seq, :minute))

        message = %{
          id: id,
          agent_id: agent_id,
          identity: :crypto.strong_rand_bytes(32),
          role: Atom.to_string(role),
          seq: seq,
          turn_id: turn,
          turn_boundary: boundary?,
          first_request_id: request,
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
      attribute(block, agent_id, message, hash)
    end

    for {message, blocks} <- messages, {:result, use_id} <- blocks do
      Repo.update_all(
        from(t in ToolCall, where: t.session_id == ^session_id and t.tool_use_id == ^use_id),
        set: [result_message_id: message.id]
      )
    end

    InvocationAttribution.recompute_session(session_id)
  end

  defp request!(at) do
    id = Ecto.UUID.generate()

    Repo.insert!(%RequestRecord{
      id: id,
      requested_model: "claude-test",
      resolved_model: "claude-test",
      backend_id: "alpha",
      status: "ok",
      http_status: 200,
      request_class: "main",
      requested_at: at,
      completed_at: at,
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, "row-#{id}"),
      hash_version: 1,
      inserted_at: at
    })

    id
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

  defp attribute({:skill_body, _name}, agent_id, message, hash) do
    Repo.insert_all(TokenAttribution, [
      %{
        id: Ecto.UUID.generate(),
        gateway_request_id: message.first_request_id,
        agent_id: agent_id,
        block_hash: hash,
        direction: "input",
        tokens: 100,
        method: "usage_exact",
        basis: "delta",
        inserted_at: DateTime.utc_now()
      }
    ])
  end

  defp attribute(_block, _agent_id, _message, _hash), do: :ok

  defp block_hash(block) do
    {type, marker, name} =
      case block do
        :text -> {"text", nil, nil}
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
end
