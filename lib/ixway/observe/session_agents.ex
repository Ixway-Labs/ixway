defmodule Ixway.Observe.SessionAgents do
  @moduledoc """
  One session's agents as a cast: who spawned whom, what each was asked to do,
  and which model did the work.

  The session page used to name every lane after its `kind`, so a session with
  fourteen subagents drew fourteen rows that each said "subagent". Everything
  needed to tell them apart was already stored; this module assembles it once
  for the timeline's lanes, the ledger's turn rows and the replay's cards.

  ## The parent is the spawning call's agent first

  `tool_calls.spawned_agent_id` links a child to the call that started it,
  and that call's `agent_id` is the parent. It is the edge that resolves on
  real traffic: on one deployment it named the parent of 209 of 254
  subagents, where `agents.parent_agent_id` named one, because Claude Code
  asserts a child's own key and never its parent's. The asserted parent is
  the fallback. An agent with neither hangs off the session's main agent
  rather than floating as a second root, which is how the replay draws it.

  ## The title and the goal are the spawn call's own words

  An `Agent` or `Task` call states a `description`: the 5-10 word label
  Claude Code itself shows for a running agent ("Trace current Analyze
  flow"). Codex's `spawn_agent` states none, and its `task_name`
  ("read_project_files") titles the child instead. It is read from the stored use block or, where content was never
  kept, from what `Ixway.Observe.ToolAsked` read of the call in memory under
  ephemeral analysis. Once forgotten, or never readable, there is no title
  and the agent is named by its `subagent_type` or its kind instead. Nothing
  is invented.

  The goal is the brief the same call handed the agent (`prompt` for Claude
  Code), whitespace-collapsed and cut at its opening 600 characters. A brief
  that is ciphertext, as Codex's `message` is, is no goal
  (`Ixway.Observe.ToolAsked.opaque?/1`). The main
  agent was spawned by no call and so has no goal here; the session page
  supplies the session's own inferred purpose for it, marked as inferred.
  """

  import Ecto.Query

  alias Ixway.Observe.{Agent, ContentBlock, ToolAsked, ToolCall, ToolCalls}
  alias Ixway.Repo

  # Long enough for every description Claude Code asks for, short enough
  # that a pasted brief cannot become a lane label.
  @title_max 90

  # A brief is the agent's whole assignment and can run to pages. The card
  # shows its opening; this is enough for the reader to know what was asked.
  @goal_max 600

  # Where a spawn call states its brief: `prompt` for Claude Code's Agent and
  # Task, `message` or `task` for the other harnesses' spawn tools.
  @goal_fields ~w(prompt message task instructions)

  @type member :: %{
          id: Ecto.UUID.t(),
          kind: String.t(),
          agent_key: String.t() | nil,
          parent_id: Ecto.UUID.t() | nil,
          depth: non_neg_integer(),
          title: String.t() | nil,
          goal: String.t() | nil,
          subagent_type: String.t() | nil,
          model: String.t() | nil,
          label: String.t(),
          first_seen_at: DateTime.t() | nil
        }

  @doc """
  The session's agents in spawn-tree order: the main agent, then each child
  under its parent, siblings by when they started.
  """
  @spec roster(session_id :: Ecto.UUID.t()) :: [member()]
  def roster(session_id) do
    agents =
      Repo.all(
        from a in Agent,
          where: a.session_id == ^session_id,
          select: %{
            id: type(a.id, Ecto.UUID),
            kind: a.kind,
            agent_key: a.agent_key,
            asserted_parent: type(a.parent_agent_id, Ecto.UUID),
            first_seen_at: a.first_seen_at
          }
      )

    spawns = spawns(session_id)
    models = models(session_id)

    agents
    |> Enum.map(fn agent ->
      spawn = Map.get(spawns, agent.id, %{})
      title = spawn[:title]
      type = spawn[:subagent_type]

      agent
      |> Map.delete(:asserted_parent)
      |> Map.merge(%{
        parent_id: spawn[:parent_id] || agent.asserted_parent,
        title: title,
        goal: spawn[:goal],
        subagent_type: type,
        model: Map.get(models, agent.id),
        label: label(agent.kind, title, type)
      })
    end)
    |> arrange()
  end

  @doc """
  The timeline's lanes in roster order, each carrying its agent's label,
  depth and model. Lanes the roster does not know — the unattributed and
  in-flight lanes, or an agent derived since the roster was read — keep their
  kind as their label and follow in their original order.
  """
  @spec arrange_lanes(lanes :: [map()], roster :: [member()]) :: [map()]
  def arrange_lanes(lanes, roster) do
    position = roster |> Enum.with_index() |> Map.new(fn {m, i} -> {m.id, {i, m}} end)

    lanes
    |> Enum.with_index()
    |> Enum.sort_by(fn {lane, index} ->
      case Map.get(position, lane.id) do
        {i, _member} -> {0, i}
        nil -> {1, index}
      end
    end)
    |> Enum.map(fn {lane, _index} ->
      case Map.get(position, lane.id) do
        {_i, member} ->
          Map.merge(
            lane,
            Map.take(member, [:label, :depth, :model, :title, :goal, :subagent_type])
          )

        nil ->
          Map.merge(lane, %{
            label: lane.kind,
            depth: 0,
            model: nil,
            title: nil,
            goal: nil,
            subagent_type: nil
          })
      end
    end)
  end

  # Main first, then each agent under its parent. A parent outside the
  # session, or a cycle (which no harness should produce, but which would
  # otherwise lose the agents on it), falls back to the root.
  defp arrange([]), do: []

  defp arrange(agents) do
    ids = MapSet.new(agents, & &1.id)
    started = &{&1.kind != "main", sortable(&1.first_seen_at), &1.id}
    root = Enum.min_by(agents, started)

    children =
      agents
      |> Enum.reject(&(&1.id == root.id))
      |> Enum.group_by(fn agent ->
        if agent.parent_id in ids and agent.parent_id != agent.id,
          do: agent.parent_id,
          else: root.id
      end)
      |> Map.new(fn {parent, kids} -> {parent, Enum.sort_by(kids, started)} end)

    {ordered, seen} = walk(root, nil, 0, children, {[], %{}})

    # Anything a cycle kept out of the walk, under the root.
    stranded =
      agents
      |> Enum.reject(&Map.has_key?(seen, &1.id))
      |> Enum.sort_by(started)
      |> Enum.map(&Map.merge(&1, %{depth: 1, parent_id: root.id}))

    Enum.reverse(ordered) ++ stranded
  end

  defp walk(agent, parent_id, depth, children, {acc, seen}) do
    if Map.has_key?(seen, agent.id) do
      {acc, seen}
    else
      acc = [Map.merge(agent, %{depth: depth, parent_id: parent_id}) | acc]
      seen = Map.put(seen, agent.id, true)

      children
      |> Map.get(agent.id, [])
      |> Enum.reduce({acc, seen}, &walk(&1, agent.id, depth + 1, children, &2))
    end
  end

  defp sortable(nil), do: 0
  defp sortable(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp sortable(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> sortable()

  # Each spawned agent's spawning call, read from the agent's side of the
  # edge (`agents.spawning_tool_use_id`), which is the authority: a call that
  # starts several agents names only one of them itself. From the call come
  # the parent, and the title, goal and type its input stated for this child.
  defp spawns(session_id) do
    rows =
      Repo.all(
        from a in Agent,
          join: t in ToolCall,
          on: t.session_id == a.session_id and t.tool_use_id == a.spawning_tool_use_id,
          left_join: cb in ContentBlock,
          on: cb.hash == t.use_block_hash,
          where: a.session_id == ^session_id and not is_nil(a.spawning_tool_use_id),
          select: %{
            child: type(a.id, Ecto.UUID),
            parent_id: type(t.agent_id, Ecto.UUID),
            content: cb.content,
            asked: cb.tool_asked,
            invoked_type:
              fragment("CASE WHEN ? = 'agent_type' THEN ? END", t.invoked_kind, t.invoked_name)
          }
      )

    openings = rows |> Enum.map(& &1.child) |> ToolCalls.openings()

    Map.new(rows, fn row ->
      input = input(row.content, row.asked)
      own = task(input, Map.get(openings, row.child))

      {row.child,
       %{
         parent_id: row.parent_id,
         title:
           text(input["description"] || input["task_name"], @title_max) ||
             headline(own["objective"]),
         goal: goal(input) |> own_goal(input, own),
         subagent_type:
           text(input["subagent_type"] || own["definition_id"] || row.invoked_type, @title_max)
       }}
    end)
  end

  # The task of a call that states several (Lemieux's `delegate` states up to
  # three, one per child) that this child was given: the one whose objective
  # its opening carries, by hash or within its text. A call of one task gives
  # it that one. Where neither tells, it is none: no task is guessed by
  # position.
  defp task(%{"tasks" => [%{} = only]}, _opening), do: only

  defp task(%{"tasks" => tasks}, %{} = opening) when is_list(tasks) do
    Enum.find(tasks, %{}, fn
      %{"objective" => objective} = task when is_binary(objective) and objective != "" ->
        :crypto.hash(:sha256, objective) == opening.sha or
          Map.get(task, "objective_sha256") == hex(opening.sha) or
          (is_binary(opening.text) and String.contains?(opening.text, objective))

      _other ->
        false
    end)
  end

  defp task(_input, _opening), do: %{}

  defp hex(sha) when is_binary(sha), do: Base.encode16(sha, case: :lower)
  defp hex(_sha), do: nil

  # A many-task call's own goal field would be every task at once; the
  # child's goal is its own task's objective.
  defp own_goal(_goal, %{"tasks" => tasks}, own) when is_list(tasks),
    do: text(own["objective"], @goal_max)

  defp own_goal(goal, _input, _own), do: goal

  # A task's objective as a title: its first sentence, which is what the
  # question was.
  defp headline(objective) when is_binary(objective) do
    objective
    |> String.split(~r/(?<=[.?!])\s/, parts: 2)
    |> hd()
    |> text(@title_max)
  end

  defp headline(_objective), do: nil

  # The call's input from its stored block; where none was kept, what
  # `Ixway.Observe.ToolAsked` read of it in memory, in the input's own shape.
  defp input(content, asked) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"input" => %{} = input}} -> input
      _other -> input(nil, asked)
    end
  end

  defp input(_absent, %{} = asked) do
    text = asked["text"] || %{}

    %{
      "description" => text["description"],
      "prompt" => text["goal"],
      "subagent_type" => get_in(asked, ["facts", "subagent_type"]),
      "tasks" => text["tasks"]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp input(_absent, _asked), do: %{}

  defp goal(input) do
    Enum.find_value(@goal_fields, fn field ->
      unless ToolAsked.opaque?(input[field]), do: text(input[field], @goal_max)
    end)
  end

  defp text(value, max) when is_binary(value) do
    case value |> String.split() |> Enum.join(" ") do
      "" -> nil
      text when byte_size(text) > max -> String.slice(text, 0, max - 1) <> "…"
      text -> text
    end
  end

  defp text(_other, _max), do: nil

  # The model that served most of each agent's requests. An agent routed to
  # two models is named by the one that did most of its work; the requests
  # table has the rest.
  defp models(session_id) do
    Repo.all(
      from r in "gateway_requests",
        where:
          type(r.derived_session_id, Ecto.UUID) == ^session_id and
            not is_nil(r.derived_agent_id) and not is_nil(r.resolved_model),
        group_by: [r.derived_agent_id, r.resolved_model],
        select: {type(r.derived_agent_id, Ecto.UUID), r.resolved_model, count()}
    )
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {agent_id, rows} ->
      {_agent, model, _count} = Enum.max_by(rows, &{elem(&1, 2), elem(&1, 1)})
      {agent_id, model}
    end)
  end

  defp label("main", _title, _type), do: "main"
  defp label(_kind, title, _type) when is_binary(title), do: title
  defp label(_kind, _title, type) when is_binary(type), do: type
  defp label(kind, _title, _type), do: kind
end
