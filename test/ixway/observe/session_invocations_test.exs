defmodule Ixway.Observe.SessionInvocationsTest do
  use Ixway.DataCase, async: false

  import Ecto.Query

  alias Ixway.Observe.{Agent, SessionInvocations, ToolCall, ToolCalls}
  alias Ixway.Repo

  setup_all do
    %{snapshot: Ixway.TreeSnapshot.build(tree: true)}
  end

  setup %{snapshot: snapshot} do
    session_id = Ixway.TreeSnapshot.restore(snapshot)
    # The corpus spawns a typed subagent, which derivation attributes; these
    # tests set attribution themselves, so they start from none.
    Repo.update_all(Ixway.Observe.ToolCall,
      set: [
        attributed_kind: nil,
        attributed_name: nil,
        attributed_source: nil,
        attributed_confidence: nil
      ]
    )

    %{session_id: session_id}
  end

  defp calls(session_id, name),
    do: Repo.all(from t in ToolCall, where: t.session_id == ^session_id and t.tool_name == ^name)

  defp set(calls, attrs),
    do: Repo.update_all(from(t in ToolCall, where: t.id in ^Enum.map(calls, & &1.id)), set: attrs)

  test "a session with no attribution has no rows and no annotations", %{session_id: session_id} do
    assert SessionInvocations.summary(session_id) == []
    assert SessionInvocations.call_attributions(session_id) == %{}

    annotated = SessionInvocations.annotate(ToolCalls.for_session(session_id), session_id)
    assert annotated != []
    assert Enum.all?(annotated, &is_nil(&1.ran_under))
  end

  test "rows count calls, errors and how each was reached", %{session_id: session_id} do
    [activation | follow_ons] = calls(session_id, "Bash")
    assert follow_ons != [], "the corpus has one Bash call; the follow-on count is vacuous"

    set([activation],
      attributed_kind: "skill",
      attributed_name: "line-stats",
      attributed_source: "self",
      attributed_confidence: "high"
    )

    set(follow_ons,
      attributed_kind: "skill",
      attributed_name: "line-stats",
      attributed_source: "turn",
      attributed_confidence: "medium"
    )

    set([hd(follow_ons)], is_error: true)

    [agent_call] = calls(session_id, "Agent")

    set([agent_call],
      invoked_kind: "agent_type",
      invoked_name: "Explore",
      attributed_kind: "agent_type",
      attributed_name: "Explore",
      attributed_source: "self",
      attributed_confidence: "high"
    )

    assert [skill, agent] = SessionInvocations.summary(session_id)

    assert %{
             kind: "skill",
             name: "line-stats",
             errors: 1,
             activations: 1,
             spawned: 0,
             subagents: nil
           } = skill

    assert skill.calls == length(follow_ons) + 1
    assert skill.follow_ons == length(follow_ons)

    # The corpus's Agent call spawned one subagent, found through the edge.
    assert %{kind: "agent_type", name: "Explore", calls: 1, activations: 1, subagents: 1} = agent
  end

  test "an agent type's row counts its subagents and the calls made under it", %{
    session_id: session_id
  } do
    [agent_call] = calls(session_id, "Agent")
    set([agent_call], invoked_kind: "agent_type", invoked_name: "Explore")

    [child] =
      Repo.all(
        from a in Agent,
          where: a.session_id == ^session_id and not is_nil(a.spawning_tool_use_id)
      )

    assert child.spawning_tool_use_id == agent_call.tool_use_id

    [bash | _] = calls(session_id, "Bash")

    set([bash],
      attributed_kind: "agent_type",
      attributed_name: "Explore",
      attributed_source: "spawn",
      attributed_confidence: "high"
    )

    assert [%{name: "Explore", calls: 1, spawned: 1, activations: 0, subagents: 1}] =
             SessionInvocations.summary(session_id)
  end

  test "another session's calls are not counted", %{session_id: session_id} do
    [bash | _] = calls(session_id, "Bash")

    set([bash],
      attributed_kind: "workflow",
      attributed_name: "ship",
      attributed_source: "self",
      attributed_confidence: "high"
    )

    assert [%{kind: "workflow", name: "ship", calls: 1}] = SessionInvocations.summary(session_id)
    assert SessionInvocations.summary(Ecto.UUID.generate()) == []
  end
end
