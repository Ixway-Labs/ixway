defmodule Ixway.Observe.ToolOutcomes do
  @moduledoc """
  Tool outcomes a harness reported over OTLP logs, joined to the calls
  ixway observed on the wire (ADR-0286).

  ## The join

  A Codex code-mode program's calls never reach the wire on their own: the
  model sends one `exec` call, and `Ixway.Observe.NestedToolCalls` reads its
  calls out of the program. Codex reports each of those calls' outcome as a
  `codex.tool_result` log event, under its own `exec-…` call id, and the log
  record's span sits in a tree whose `exec` span carries the model's call id
  (`tool_source = "direct"`). So:

    1. **Place** (`resolve/1`): walk the stored span ancestry from the event's
       span to the nearest `direct` tool span other than the call's own. Its
       `call_id` is `parent_call_id`. An event whose own span is `direct` is a
       top-level call and is placed with `parent_call_id = ""`. Where a
       program's calls start a new trace (Codex 0.169's code-mode host), the
       walk crosses from the `code_mode.grpc.callback` root to the
       `code_mode.grpc.execute` span with the same `execution.id`.
    2. **Match** (`reported/1`): the wire call with that `tool_use_id`, in a
       session of the same project, owns the nested rows. Within that parent,
       per tool name, an event whose arguments digest equals exactly one
       row's is pinned to it. The rest pair by order when the counts agree;
       when they do not, they apply only if every event agrees.
    3. **Apply**: `NestedToolCalls` overlays a matched event's verdict
       (`Ixway.Observe.ToolCallOutcome.error?/1`) over what the program
       printed, and re-derives the `exec` call's state.

  Logs, spans and the proxied requests arrive in any order. Each step is
  idempotent and re-run, so whichever arrives last completes the join. An
  event that cannot be placed or matched changes nothing: the call stays
  unknown.

  ## Authority

  A telemetry credential speaks for its project only: an event is matched
  only to calls in sessions whose verified project is the credential's.
  """

  import Ecto.Query

  alias Ixway.Observe.{NestedToolCall, NestedToolCalls, ToolCall, ToolCallOutcome}
  alias Ixway.Observe.ToolOutcomes.Worker
  alias Ixway.Repo

  @max_depth 48
  @batch 500

  @doc "Stores reported outcomes for a project and schedules their join."
  @spec store(project_id :: Ecto.UUID.t(), outcomes :: [map()]) :: :ok
  def store(_project_id, []), do: :ok

  def store(project_id, outcomes) do
    now = DateTime.utc_now()

    rows =
      outcomes
      |> Enum.map(fn outcome ->
        outcome
        |> Map.take([
          :trace_id,
          :span_id,
          :call_id,
          :tool_name,
          :conversation_id,
          :seq,
          :success,
          :exit_code,
          :duration_ms,
          :output_truncated,
          :arguments_sha256,
          :mcp_server,
          :mcp_server_origin
        ])
        |> Map.merge(%{
          id: Ecto.UUID.generate(),
          project_id: project_id,
          event_key: event_key(outcome),
          mcp: outcome.mcp?,
          inserted_at: now,
          updated_at: now
        })
      end)
      |> Enum.uniq_by(& &1.event_key)

    Repo.insert_all(ToolCallOutcome, rows,
      on_conflict: :nothing,
      conflict_target: [:project_id, :event_key]
    )

    Worker.schedule(project_id)
  end

  defp event_key(outcome) do
    :crypto.hash(:sha256, [
      outcome.trace_id || "",
      0,
      outcome.span_id || "",
      0,
      outcome.call_id,
      0,
      Integer.to_string(outcome.seq || -1)
    ])
  end

  @doc """
  Places this project's unplaced outcomes in their span trees and re-derives
  the calls they now reach. Returns how many are still unplaced, which the
  worker uses to decide whether to look again.
  """
  @spec resolve(project_id :: Ecto.UUID.t()) :: %{
          placed: non_neg_integer(),
          pending: non_neg_integer()
        }
  def resolve(project_id) do
    unplaced =
      Repo.all(
        from o in ToolCallOutcome,
          where: o.project_id == ^project_id and is_nil(o.parent_call_id),
          where: not is_nil(o.trace_id) and not is_nil(o.span_id),
          order_by: o.inserted_at,
          limit: @batch
      )

    placed =
      for outcome <- unplaced,
          parent = place(project_id, outcome),
          is_binary(parent) do
        Repo.update_all(from(o in ToolCallOutcome, where: o.id == ^outcome.id),
          set: [parent_call_id: parent, updated_at: DateTime.utc_now()]
        )

        {parent, outcome.call_id}
      end

    {direct, nested} = Enum.split_with(placed, fn {parent, _call_id} -> parent == "" end)

    nested
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> parents(project_id)
    |> NestedToolCalls.resettle()

    direct
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> parents(project_id)
    |> apply_direct()

    %{placed: length(placed), pending: length(unplaced) - length(placed)}
  end

  @doc """
  Applies placed top-level reports to these wire calls (by agent and
  `tool_use_id`, as accretion absorbs them).

  The wire's reading stays primary. A report fills `is_error` only where the
  wire says nothing (`error_source = "telemetry"`); its own verdict is kept
  in `reported_error` either way, so a disagreement with the wire is visible.
  The report itself (exit code, success, duration, truncation) is the linked
  `tool_call_outcomes` row.
  """
  @spec apply_direct(agent_id :: Ecto.UUID.t(), use_ids :: [String.t()]) :: :ok
  def apply_direct(_agent_id, []), do: :ok

  def apply_direct(agent_id, use_ids) do
    Repo.all(
      from t in ToolCall,
        where: t.agent_id == ^agent_id and t.tool_use_id in ^use_ids,
        select: t.id
    )
    |> apply_direct()
  end

  defp apply_direct([]), do: :ok

  defp apply_direct(tool_call_ids) do
    calls =
      Repo.all(
        from t in ToolCall,
          join: s in "sessions",
          on: s.id == type(t.session_id, :binary_id),
          where: t.id in ^tool_call_ids and s.project_scope_state == "verified",
          where: not is_nil(s.project_id),
          select: %{
            id: t.id,
            tool_use_id: t.tool_use_id,
            is_error: t.is_error,
            error_source: t.error_source,
            project_id: type(s.project_id, Ecto.UUID)
          }
      )

    reports = latest_direct_reports(calls)

    for call <- calls, report = Map.get(reports, {call.project_id, call.tool_use_id}), report do
      apply_report(call, report)
    end

    :ok
  end

  defp latest_direct_reports([]), do: %{}

  defp latest_direct_reports(calls) do
    projects = calls |> Enum.map(& &1.project_id) |> Enum.uniq()
    call_ids = calls |> Enum.map(& &1.tool_use_id) |> Enum.uniq()

    Repo.all(
      from o in ToolCallOutcome,
        where: o.project_id in ^projects and o.call_id in ^call_ids and o.parent_call_id == "",
        order_by: [asc: o.inserted_at]
    )
    |> Map.new(&{{&1.project_id, &1.call_id}, &1})
  end

  defp apply_report(call, report) do
    verdict = ToolCallOutcome.error?(report)
    wire = if call.error_source == "telemetry", do: nil, else: call.is_error

    Repo.update_all(from(o in ToolCallOutcome, where: o.id == ^report.id),
      set: [tool_call_id: call.id]
    )

    set =
      cond do
        is_nil(verdict) -> [reported_error: nil]
        is_nil(wire) -> [is_error: verdict, error_source: "telemetry", reported_error: verdict]
        true -> [reported_error: verdict]
      end

    Repo.update_all(from(t in ToolCall, where: t.id == ^call.id), set: set)
  end

  # The event's span and its ancestors, nearest first. A parentless
  # `code_mode.grpc.callback` (Codex 0.169 starts a new trace for a program's
  # tool calls) continues at the `code_mode.grpc.execute` span sharing its
  # `execution.id`, whose ancestors include the program's `exec` call.
  @ancestry """
  WITH RECURSIVE chain AS (
    SELECT s.trace_id, s.span_id, s.parent_span_id, s.name, s.attributes, 0 AS depth
    FROM app_spans s
    WHERE s.project_id = $1 AND s.trace_id = $2 AND s.span_id = $3
    UNION ALL
    SELECT p.trace_id, p.span_id, p.parent_span_id, p.name, p.attributes, c.depth + 1
    FROM chain c
    CROSS JOIN LATERAL (
      SELECT a.trace_id, a.span_id, a.parent_span_id, a.name, a.attributes
      FROM app_spans a
      WHERE a.project_id = $1 AND a.trace_id = c.trace_id AND a.span_id = c.parent_span_id
      UNION ALL
      SELECT a.trace_id, a.span_id, a.parent_span_id, a.name, a.attributes
      FROM app_spans a
      WHERE c.parent_span_id IS NULL AND c.name = 'code_mode.grpc.callback'
        AND a.project_id = $1 AND a.name = 'code_mode.grpc.execute'
        AND (a.attributes->>'execution.id') = (c.attributes->>'execution.id')
    ) p
    WHERE c.depth < $4
  )
  SELECT attributes->>'call_id', attributes->>'tool_source', parent_span_id IS NULL
  FROM chain ORDER BY depth
  """

  # The parent's call id, "" for a top-level call, or nil while the spans
  # that would say are not stored yet.
  defp place(project_id, outcome) do
    %{rows: chain} =
      Repo.query!(@ancestry, [
        Ecto.UUID.dump!(project_id),
        outcome.trace_id,
        outcome.span_id,
        @max_depth
      ])

    {_below, from_own} =
      Enum.split_while(chain, fn [call_id, source, _root?] ->
        not (call_id == outcome.call_id and is_binary(source))
      end)

    case from_own do
      [] ->
        nil

      [[_own, "direct", _root?] | _ancestors] ->
        ""

      [_own | ancestors] ->
        ancestors
        |> Enum.find(fn [call_id, source, _root?] ->
          source == "direct" and is_binary(call_id)
        end)
        |> case do
          [call_id, _source, _root?] -> call_id
          nil -> nil
        end
    end
  end

  # Wire calls a placed outcome names, in sessions of the reporting project.
  defp parents([], _project_id), do: []

  defp parents(call_ids, project_id) do
    Repo.all(
      from t in ToolCall,
        join: s in "sessions",
        on: s.id == type(t.session_id, :binary_id),
        where: t.tool_use_id in ^call_ids,
        where: s.project_id == type(^project_id, :binary_id),
        where: s.project_scope_state == "verified",
        select: t.id
    )
  end

  @doc """
  The reported verdict for each of these nested rows (all of one program)
  that a placed outcome matches, linking the outcomes it used. Rows no
  outcome speaks for are absent, so the printed reading stands.
  """
  @spec reported(nested_ids :: [Ecto.UUID.t()]) :: %{Ecto.UUID.t() => boolean()}
  def reported([]), do: %{}

  def reported(nested_ids) do
    rows =
      Repo.all(
        from n in NestedToolCall,
          join: t in ToolCall,
          on: t.id == n.tool_call_id,
          join: s in "sessions",
          on: s.id == type(t.session_id, :binary_id),
          where: n.id in ^nested_ids and s.project_scope_state == "verified",
          order_by: n.ordinal,
          select: %{
            id: n.id,
            tool_name: n.tool_name,
            input_sha256: n.input_sha256,
            parent_call_id: t.tool_use_id,
            project_id: type(s.project_id, Ecto.UUID)
          }
      )

    case rows do
      [] ->
        %{}

      [%{parent_call_id: parent, project_id: project} | _rest] when not is_nil(project) ->
        outcomes =
          Repo.all(
            from o in ToolCallOutcome,
              where: o.project_id == ^project and o.parent_call_id == ^parent,
              order_by: [o.seq, o.inserted_at]
          )

        rows |> match(outcomes) |> link()

      _unscoped ->
        %{}
    end
  end

  defp match(rows, outcomes) do
    by_name = Enum.group_by(outcomes, & &1.tool_name)

    rows
    |> Enum.group_by(& &1.tool_name)
    |> Enum.flat_map(fn {name, named} -> match_named(named, Map.get(by_name, name, [])) end)
  end

  defp match_named(_rows, []), do: []

  defp match_named(rows, events) do
    {pinned, rows, events} = pin(rows, events)

    rest =
      cond do
        rows == [] or events == [] -> []
        length(rows) == length(events) -> Enum.zip(rows, events)
        uniform?(events) -> for row <- rows, do: {row, hd(events)}
        true -> []
      end

    pinned ++ rest
  end

  # An event whose arguments digest names exactly one row is that row's.
  defp pin(rows, events) do
    Enum.reduce(events, {[], rows, []}, fn event, {pinned, rows, unpinned} ->
      case Enum.filter(
             rows,
             &(is_binary(event.arguments_sha256) and &1.input_sha256 == event.arguments_sha256)
           ) do
        [row] -> {[{row, event} | pinned], List.delete(rows, row), unpinned}
        _none_or_many -> {pinned, rows, unpinned ++ [event]}
      end
    end)
  end

  defp uniform?([first | rest]),
    do: Enum.all?(rest, &(ToolCallOutcome.error?(&1) == ToolCallOutcome.error?(first)))

  defp link(pairs) do
    for {row, event} <- pairs, into: %{} do
      Repo.update_all(from(o in ToolCallOutcome, where: o.id == ^event.id),
        set: [nested_tool_call_id: row.id]
      )

      {row.id, ToolCallOutcome.error?(event)}
    end
    |> Map.reject(fn {_id, verdict} -> is_nil(verdict) end)
  end
end
