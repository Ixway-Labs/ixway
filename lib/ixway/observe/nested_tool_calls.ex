defmodule Ixway.Observe.NestedToolCalls do
  @moduledoc """
  Derives the calls a Codex code-mode program makes into
  `nested_tool_calls`, and the program's own error state from them
  (ADR-0285).

  ## Two halves, as for every call

  The program is in the `tool_use` block and the evidence in the
  `tool_result`, and accretion absorbs either first. So each half stores
  what it can say on the parent `tool_calls` row — the use half its
  readability (`program_complete`) and one nested row per stated call, the
  result half its script status and printed per-call statuses — and
  `settle/2` attributes once both are present, whichever came second.

  ## What the wire call's `is_error` becomes

  For a code-mode `exec` with a recognised script status, the parent's
  `is_error` is `Ixway.Dialect.Responses.CodeMode.attribute/3`'s answer, not
  the result block's own (which is unknown for every status but `Script
  failed`). Unknown stays NULL: a completed script whose calls cannot be
  matched to statuses is not a success.

  Nothing here changes a block, its hash or what was forwarded; the nested
  rows are derived metadata and are rebuilt with the thread.
  """

  import Ecto.Query

  alias Ixway.Dialect.Responses.CodeMode
  alias Ixway.Observe.{NestedToolCall, ToolCall, ToolOutcomes}
  alias Ixway.Repo

  # Codex's code-mode tool. A name here is a candidate only: the input must
  # also be a freeform string, which no JSON-arguments tool sends.
  @program_tools ~w(exec)

  @type program :: %{
          complete?: boolean(),
          calls: [%{name: String.t(), input_sha256: binary() | nil}]
        }
  @type script :: %{status: String.t(), steps: [boolean()]}

  @doc """
  The program a `tool_use` block states, with each call's input digested by
  `digest`, or `nil` when the block is not a code-mode program.
  """
  @spec program(raw :: map(), digest :: (term() -> binary())) :: program() | nil
  def program(%{"name" => name, "input" => input}, digest)
      when name in @program_tools and is_binary(input) do
    %{calls: calls, complete?: complete?} = CodeMode.program(input)

    %{
      complete?: complete?,
      calls:
        Enum.map(calls, fn
          %{name: call, input: {:ok, value}} -> %{name: call, input_sha256: digest.(value)}
          %{name: call, input: :dynamic} -> %{name: call, input_sha256: nil}
        end)
    }
  end

  def program(_raw, _digest), do: nil

  @doc "The code-mode evidence a `tool_result` block carries, or `nil`."
  @spec script(raw :: map()) :: script() | nil
  def script(raw), do: raw |> Map.get("content") |> CodeMode.evidence()

  @doc """
  The program as settlement stores it beside the block identity
  (ADR-0278's metadata, ADR-0285's columns), and back.
  """
  @spec to_columns(program() | nil, script() | nil) :: map()
  def to_columns(program, script) do
    %{
      tool_program_complete: program && program.complete?,
      tool_nested_names: program && Enum.map(program.calls, & &1.name),
      tool_nested_input_sha256s: program && Enum.map(program.calls, & &1.input_sha256),
      tool_script_status: script && script.status,
      tool_step_errors: script && script.steps
    }
  end

  @doc "Reconstructs nested tool call evidence from the stored names, input digests and completeness flag."
  @spec from_columns(map()) :: {program() | nil, script() | nil}
  def from_columns(row) do
    program =
      if is_boolean(row.program_complete) do
        calls =
          Enum.zip_with(row.nested_names || [], row.nested_input_sha256s || [], fn name, sha ->
            %{name: name, input_sha256: sha}
          end)

        %{complete?: row.program_complete, calls: calls}
      end

    script =
      if is_binary(row.script_status),
        do: %{status: row.script_status, steps: row.step_errors || []}

    {program, script}
  end

  @doc """
  Writes the nested rows for the program halves just upserted, records the
  script halves' evidence, then attributes every call that now has both.
  """
  @spec absorb(halves :: [{Ecto.UUID.t(), map(), map()}], Ecto.UUID.t(), Ecto.UUID.t()) :: :ok
  def absorb(halves, agent_id, session_id) do
    programs = for {_message, _block, %{use_id: id, program: %{} = p}} <- halves, do: {id, p}
    scripts = for {_message, _block, %{result_of: id, script: %{} = s}} <- halves, do: {id, s}
    ids = Enum.uniq(Enum.map(programs, &elem(&1, 0)) ++ Enum.map(scripts, &elem(&1, 0)))

    if ids != [] do
      parents = parents(agent_id, ids)
      write_programs(programs, parents, agent_id, session_id)
      write_scripts(scripts, parents)
      settle(agent_id, ids)
    end

    :ok
  end

  defp parents(agent_id, ids) do
    Repo.all(
      from t in ToolCall,
        where: t.agent_id == ^agent_id and t.tool_use_id in ^ids,
        select: {t.tool_use_id, t.id}
    )
    |> Map.new()
  end

  defp write_programs(programs, parents, agent_id, session_id) do
    now = DateTime.utc_now()

    for {use_id, program} <- Enum.uniq_by(programs, &elem(&1, 0)),
        parent = Map.get(parents, use_id),
        not is_nil(parent) do
      Repo.update_all(from(t in ToolCall, where: t.id == ^parent),
        set: [program_complete: program.complete?]
      )

      rows =
        program.calls
        |> Enum.with_index()
        |> Enum.map(fn {call, ordinal} ->
          %{
            id: Ecto.UUID.generate(),
            tool_call_id: parent,
            session_id: session_id,
            agent_id: agent_id,
            ordinal: ordinal,
            tool_name: call.name,
            input_sha256: call.input_sha256,
            inserted_at: now,
            updated_at: now
          }
        end)

      if rows != [] do
        Repo.insert_all(NestedToolCall, rows,
          on_conflict: {:replace, [:tool_name, :input_sha256, :updated_at]},
          conflict_target: [:tool_call_id, :ordinal]
        )
      end
    end

    :ok
  end

  defp write_scripts(scripts, parents) do
    for {use_id, script} <- Enum.uniq_by(scripts, &elem(&1, 0)),
        parent = Map.get(parents, use_id),
        not is_nil(parent) do
      Repo.update_all(from(t in ToolCall, where: t.id == ^parent),
        set: [script_status: script.status, step_errors: script.steps]
      )
    end

    :ok
  end

  # Both halves present: attribute. Either missing: leave what the halves
  # wrote, which is unknown for the nested rows and the result's own reading
  # for the parent.
  defp settle(agent_id, ids) do
    from(t in ToolCall, where: t.agent_id == ^agent_id and t.tool_use_id in ^ids)
    |> settle_where()
  end

  @doc """
  Re-attributes these code-mode calls, for a reported outcome
  (`Ixway.Observe.ToolOutcomes`) that arrived after their halves did.
  """
  @spec resettle(tool_call_ids :: [Ecto.UUID.t()]) :: :ok
  def resettle([]), do: :ok
  def resettle(ids), do: from(t in ToolCall, where: t.id in ^ids) |> settle_where()

  # A program's calls take the harness's own report where there is one, and
  # the statuses the program printed otherwise. The `exec` call's state needs
  # its script status, so it waits for the result half.
  defp settle_where(query) do
    parents =
      Repo.all(
        from t in query,
          where: not is_nil(t.program_complete),
          select: %{
            id: t.id,
            complete?: t.program_complete,
            status: t.script_status,
            steps: t.step_errors
          }
      )

    Enum.each(parents, &settle_parent/1)
  end

  defp settle_parent(parent) do
    nested =
      Repo.all(
        from n in NestedToolCall,
          where: n.tool_call_id == ^parent.id,
          order_by: n.ordinal,
          select: n.id
      )

    steps = parent.steps || []
    evidence = parent.status && %{status: parent.status, steps: steps}
    {_exec, printed} = CodeMode.attribute(length(nested), parent.complete?, evidence)
    reported = ToolOutcomes.reported(nested)

    errors =
      Enum.zip_with(nested, printed, fn id, printed ->
        case Map.fetch(reported, id) do
          {:ok, verdict} -> verdict
          :error -> printed
        end
      end)

    for {id, error} <- Enum.zip(nested, errors) do
      Repo.update_all(from(n in NestedToolCall, where: n.id == ^id), set: [is_error: error])
    end

    if parent.status do
      exec = CodeMode.exec_error(parent.status, parent.complete?, steps, errors)

      Repo.update_all(from(t in ToolCall, where: t.id == ^parent.id),
        set: [is_error: exec, error_source: nil]
      )
    end

    :ok
  end
end
