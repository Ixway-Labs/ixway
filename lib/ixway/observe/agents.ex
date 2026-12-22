defmodule Ixway.Observe.Agents do
  @moduledoc """
  The asserted agent graph of one session: resolving each child's parent, and
  deciding which actor is the root (ADR-0113).

  ## Why this is not decided per request

  The agent insert inside `Ixway.Observe.Accretion` sees one request and can
  answer one question: did it assert an agent key. That is enough for `kind` as
  long as
  the harness labels only its children, which is what Claude Code does — the
  reference corpus asserts `agent_id` on five exchanges and
  `parent_agent_id` on none. A harness where *everything* is an agent labels
  its root too, and under that rule alone its session has no main agent at
  all.

  Whether an actor is a root is a property of the session's **edge set**, not
  of any one request: the root is the agent others claim as their parent and
  which claims no parent of its own. So it is settled here, after accretion,
  from whatever edges the session has so far — the same shape as
  `Ixway.Observe.ToolCalls.link_spawns/1`, and for the same reason: the two
  ends of an edge do not arrive together.

  ## Every write is guarded, so a concurrent derive converges

  `parent_agent_id` is only ever written where it is `NULL`, and `kind` only
  where it is still `"subagent"`. Two derives racing on one session therefore
  reach the same state rather than flipping a row between them, and a re-derive
  of history cannot demote an agent a later request already promoted.

  A parent named but never seen — a `parent_agent_key` matching no agent row —
  leaves `parent_agent_id` NULL and is not an error: the assertion is kept, the
  edge resolves if that actor ever sends a request of its own, and no empty
  lane is invented for an actor with no traffic. `mix ixway.audit` counts them.
  """

  import Ecto.Query

  alias Ixway.Observe.Agent
  alias Ixway.Repo

  @doc """
  Resolves parent edges and promotes roots for one session.

  Idempotent and callable at any point in derivation order. Returns `:ok`.
  """
  @spec reconcile(session_id :: Ecto.UUID.t()) :: :ok
  def reconcile(session_id) do
    agents =
      Repo.all(
        from a in Agent,
          where: a.session_id == ^session_id,
          select: %{
            id: a.id,
            agent_key: a.agent_key,
            kind: a.kind,
            parent_agent_key: a.parent_agent_key,
            parent_agent_id: a.parent_agent_id
          }
      )

    by_key = for %{agent_key: key} = agent <- agents, is_binary(key), into: %{}, do: {key, agent}
    claimed = for %{parent_agent_key: key} <- agents, is_binary(key), into: MapSet.new(), do: key

    Enum.each(agents, fn agent ->
      resolve_parent(agent, by_key)
      promote_root(agent, claimed)
    end)

    :ok
  end

  @doc """
  Records a parent assertion on an agent that has none yet.

  The first assertion names the parent. Later assertions leave it in place,
  the same rule accretion applies when it upserts the agent's span.
  """
  @spec assert_parent(agent_id :: Ecto.UUID.t(), parent_key :: String.t() | nil) :: :ok
  def assert_parent(_agent_id, nil), do: :ok

  def assert_parent(agent_id, parent_key) when is_binary(parent_key) do
    Repo.update_all(
      from(a in Agent, where: a.id == ^agent_id and is_nil(a.parent_agent_key)),
      set: [parent_agent_key: parent_key, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  Audit findings for `mix ixway.audit` (ADR-0015): what the asserted graph
  says that the rows cannot support.

  Both are coverage rather than defect. A dangling parent assertion is a
  harness naming an actor that never sent a request — normal while a session
  is live, worth seeing if it persists. A session with several roots is a
  harness that labels some actors and not others; the tree still draws them,
  but "which lane is the main loop" has more than one answer.
  """
  @spec graph_findings(since :: DateTime.t() | nil) :: [String.t()]
  def graph_findings(since) do
    dangling_parents(since) ++ multi_root_sessions(since)
  end

  defp dangling_parents(since) do
    count =
      Repo.one(
        from a in scope(since),
          where: not is_nil(a.parent_agent_key) and is_nil(a.parent_agent_id),
          select: count()
      )

    if count == 0 do
      []
    else
      [
        "#{count} agent(s) assert a parent that never sent a request of its own — " <>
          "the edge resolves if that actor appears; nothing to repair otherwise"
      ]
    end
  end

  defp multi_root_sessions(since) do
    sessions =
      Repo.all(
        from a in scope(since),
          where: a.kind == "main",
          group_by: a.session_id,
          having: count() > 1,
          select: a.session_id
      )

    case sessions do
      [] ->
        []

      ids ->
        [
          "#{length(ids)} session(s) hold more than one main agent — a harness labelling " <>
            "some actors and not others; `kind` is ambiguous for those sessions"
        ]
    end
  end

  defp scope(nil), do: Agent
  defp scope(since), do: from(a in Agent, where: a.inserted_at >= ^since)

  defp resolve_parent(%{parent_agent_key: key, parent_agent_id: nil, id: id}, by_key)
       when is_binary(key) do
    case Map.get(by_key, key) do
      %{id: parent_id} when parent_id != id ->
        Repo.update_all(
          from(a in Agent, where: a.id == ^id and is_nil(a.parent_agent_id)),
          set: [parent_agent_id: parent_id, updated_at: DateTime.utc_now()]
        )

      _absent_or_self ->
        :ok
    end
  end

  defp resolve_parent(_agent, _by_key), do: :ok

  # The promotion, and the one rule that keeps it from oscillating: an agent
  # asserting a parent of its own is never a root, so a self-parenting
  # assertion cannot promote itself.
  defp promote_root(%{kind: "subagent", parent_agent_key: nil, agent_key: key, id: id}, claimed)
       when is_binary(key) do
    if MapSet.member?(claimed, key) do
      Repo.update_all(
        from(a in Agent, where: a.id == ^id and a.kind == "subagent"),
        set: [kind: "main", updated_at: DateTime.utc_now()]
      )
    end

    :ok
  end

  defp promote_root(_agent, _claimed), do: :ok
end
