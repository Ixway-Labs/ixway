defmodule Ixway.Observe.SessionInvocations do
  @moduledoc """
  What one session's tool calls ran under (ADR-0289, decision 6), read from
  the attribution `Ixway.Observe.InvocationAttribution` stored on
  `tool_calls`.

  `call_attributions/1` is the per-call reading the tool-call table shows;
  `summary/1` is the per-skill, per-workflow, per-agent-type roll-up. Names
  are metadata with `tool_name`'s visibility (decision 5), so neither needs a
  content permission. A call that ran under nothing recognized is absent from
  both: it is never spread across skills.
  """

  import Ecto.Query

  alias Ixway.Observe.{Agent, ToolCall}
  alias Ixway.Repo

  @type attribution :: %{
          kind: String.t(),
          name: String.t(),
          source: String.t() | nil,
          confidence: String.t() | nil
        }

  @type row :: %{
          kind: String.t(),
          name: String.t(),
          calls: non_neg_integer(),
          errors: non_neg_integer(),
          activations: non_neg_integer(),
          follow_ons: non_neg_integer(),
          spawned: non_neg_integer(),
          subagents: non_neg_integer() | nil
        }

  @kind_order %{"skill" => 0, "workflow" => 1, "agent_type" => 2}

  @doc "Each attributed call's id, mapped to what it ran under."
  @spec call_attributions(session_id :: Ecto.UUID.t()) :: %{String.t() => attribution()}
  def call_attributions(session_id) do
    from(t in ToolCall,
      where: t.session_id == ^session_id and not is_nil(t.attributed_name),
      select:
        {t.id, t.attributed_kind, t.attributed_name, t.attributed_source, t.attributed_confidence}
    )
    |> Repo.all()
    |> Map.new(fn {id, kind, name, source, confidence} ->
      {id, %{kind: kind, name: name, source: source, confidence: confidence}}
    end)
  end

  @doc """
  `calls` with `:ran_under` (an attribution or nil) on each, for a table that
  shows and sorts by it.
  """
  @spec annotate(calls :: [map()], session_id :: Ecto.UUID.t()) :: [map()]
  def annotate(calls, session_id) do
    by_call = call_attributions(session_id)
    Enum.map(calls, &Map.put(&1, :ran_under, Map.get(by_call, &1.id)))
  end

  @doc """
  One row per `{kind, name}` the session's calls ran under: the calls under
  it, the errors among them, and how they were reached (`activations` are the
  calls that were the activation, `follow_ons` the calls after one in the same
  turn, `spawned` the calls of a subagent spawned under it). `subagents`
  counts the session's agents of that type, for `agent_type` rows and nil
  otherwise. Skills first, then workflows, then agent types; busiest first.
  Empty when nothing ran under anything.
  """
  @spec summary(session_id :: Ecto.UUID.t()) :: [row()]
  def summary(session_id) do
    rows =
      Repo.all(
        from t in ToolCall,
          where: t.session_id == ^session_id and not is_nil(t.attributed_name),
          group_by: [t.attributed_kind, t.attributed_name],
          select: %{
            kind: t.attributed_kind,
            name: t.attributed_name,
            calls: count(t.id),
            errors: filter(count(t.id), t.is_error == true),
            activations: filter(count(t.id), t.attributed_source == "self"),
            follow_ons: filter(count(t.id), t.attributed_source == "turn"),
            spawned: filter(count(t.id), t.attributed_source == "spawn")
          }
      )

    subagents = subagent_counts(session_id)

    rows
    |> Enum.map(fn row ->
      Map.put(row, :subagents, if(row.kind == "agent_type", do: Map.get(subagents, row.name, 0)))
    end)
    |> Enum.sort_by(&{Map.get(@kind_order, &1.kind, 9), -&1.calls, &1.name})
  end

  # Agents by the type their spawning call invoked, through the spawn edge
  # (decision 4): a re-link changes it with the edge.
  defp subagent_counts(session_id) do
    from(a in Agent,
      join: t in ToolCall,
      on: t.session_id == a.session_id and t.tool_use_id == a.spawning_tool_use_id,
      where:
        a.session_id == ^session_id and t.invoked_kind == "agent_type" and
          not is_nil(t.invoked_name),
      group_by: t.invoked_name,
      select: {t.invoked_name, count(a.id, :distinct)}
    )
    |> Repo.all()
    |> Map.new()
  end
end
