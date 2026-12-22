defmodule Ixway.Audit.Runner do
  @moduledoc """
  Sequential, bounded audit checks with explicit incomplete coverage.

  Each check gets a fresh process and a read-only database transaction, a
  server-side statement/lock bound, and a whole-check deadline. Global checks
  retain global scope. A resume reuses historical check intervals, never a
  common database snapshot or a fresh certification. Run all checks again for
  fresh evidence. Check callbacks may return `{:unverifiable, text}` alongside
  findings and notes; these coverage gaps cannot produce an OK result.
  """
  alias Ixway.Audit.Check
  alias Ixway.Repo

  @doc "Executes selected checks with separate time budgets and records freshness and completeness."
  @spec run([Check.t()], keyword()) :: map()
  def run(checks, opts \\ []) do
    check_ms = bound!(opts, :check_timeout_ms, 30_000, 1..300_000)
    run_ms = bound!(opts, :run_timeout_ms, 300_000, 1..3_600_000)
    statement_ms = bound!(opts, :statement_timeout_ms, 10_000, 1..300_000)
    fingerprint = Keyword.get_lazy(opts, :fingerprint, &fingerprint/0)

    selected = Keyword.get(opts, :only, Enum.map(checks, & &1.id))

    context = %{
      since: opts[:since],
      detail: opts[:detail] == true,
      statement_timeout_ms: statement_ms,
      check_timeout_ms: check_ms,
      run_timeout_ms: run_ms,
      selected_check_ids: selected
    }

    previous = resume!(opts[:resume], checks, fingerprint, context)

    unless is_list(selected) and selected -- Enum.map(checks, & &1.id) == [],
      do: raise(ArgumentError, "unknown audit check")

    started = DateTime.utc_now()
    deadline = System.monotonic_time(:millisecond) + run_ms
    {:ok, supervisor} = Task.Supervisor.start_link()

    try do
      header = %{
        schema_version: 1,
        fingerprint: fingerprint,
        context: context,
        started_at: started
      }

      state = %{
        deadline: deadline,
        check_ms: check_ms,
        statement_ms: statement_ms,
        supervisor: supervisor,
        previous: previous,
        selected: selected,
        opts: opts
      }

      results = execute_checks(checks, state, header)
      finish(header, results)
    after
      Supervisor.stop(supervisor)
    end
  end

  defp execute_checks(checks, state, header) do
    {results, _completed} =
      Enum.map_reduce(checks, [], fn check, completed ->
        result = select_check(check, state)
        completed = completed ++ [result]
        checkpoint(state.opts[:checkpoint], checks, completed, header)
        {result, completed}
      end)

    results
  end

  defp select_check(check, state) do
    remaining = state.deadline - System.monotonic_time(:millisecond)

    case state.previous[check.id] do
      %{"status" => "complete"} = previous ->
        restore(previous, check)

      _ ->
        cond do
          check.id not in state.selected ->
            skipped(check, "not_selected")

          remaining <= 0 ->
            skipped(check, "run_deadline")

          true ->
            execute(
              state.supervisor,
              check,
              min(state.check_ms, remaining),
              state.statement_ms,
              state.opts
            )
        end
    end
  end

  defp checkpoint(nil, _checks, _completed, _header), do: :ok

  defp checkpoint(callback, checks, completed, header) do
    callback.(
      Map.merge(header, %{
        finished_at: DateTime.utc_now(),
        complete: false,
        fresh: false,
        ok: false,
        checkpoint: true,
        checks: completed ++ Enum.map(Enum.drop(checks, length(completed)), &base/1)
      })
    )
  end

  defp finish(header, results) do
    complete = Enum.all?(results, &(&1.status == "complete"))
    fresh = not Enum.any?(results, & &1.resumed)

    Map.merge(header, %{
      finished_at: DateTime.utc_now(),
      snapshot: "independent per-check intervals; no shared snapshot",
      complete: complete,
      fresh: fresh,
      ok:
        complete and fresh and Enum.all?(results, &(&1.findings == [] and &1.unverifiable == [])),
      checks: results
    })
  end

  defp execute(supervisor, check, timeout, statement_ms, opts) do
    started = DateTime.utc_now()
    executor = Keyword.get(opts, :executor, &database(&1, statement_ms, timeout))

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        # Checks read; the authority lock would outlive them for their whole
        # transaction and stall the gateway's key refresh and every command.
        Ixway.Access.refuse_lock()

        try do
          {:complete, executor.(check.run)}
        rescue
          error in Postgrex.Error ->
            if error.postgres[:code] in [:query_canceled, :lock_not_available],
              do: {:timeout, "database statement/lock deadline"},
              else: {:error, "database error: #{error.postgres[:code]}"}

          error ->
            {:error, "check raised #{inspect(error.__struct__)}"}
        catch
          kind, _reason -> {:error, "check terminated: #{kind}"}
        end
      end)

    outcome =
      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> result
        {:exit, _reason} -> {:error, "check process exited"}
        nil -> {:timeout, "whole-check deadline"}
      end

    check
    |> base()
    |> Map.merge(%{started_at: started, finished_at: DateTime.utc_now()})
    |> outcome(outcome)
  end

  defp database(check, statement_ms, timeout) do
    {:error, {:audit_result, result}} =
      Repo.transaction(
        fn ->
          # Values are validated integers, never user-authored SQL.
          Repo.query!("SELECT set_config('statement_timeout', $1, true)", ["#{statement_ms}ms"])

          Repo.query!("SELECT set_config('lock_timeout', $1, true)", [
            "#{min(statement_ms, 1_000)}ms"
          ])

          Repo.query!("SELECT set_config('max_parallel_workers_per_gather', '0', true)")
          Repo.query!("SELECT set_config('work_mem', '4MB', true)")
          Repo.query!("SELECT set_config('transaction_read_only', 'on', true)")
          result = check.()
          # Roll back even on success: local GUCs cannot leak into an enclosing
          # transaction (including SQL Sandbox callers). No audit writes commit.
          Repo.rollback({:audit_result, result})
        end,
        timeout: timeout + 1_000
      )

    result
  end

  defp outcome(row, {:complete, values}) when is_list(values) do
    if Enum.all?(
         values,
         &(is_binary(&1) or match?({:note, text} when is_binary(text), &1) or
             match?({:unverifiable, text} when is_binary(text), &1))
       ) do
      Map.merge(row, %{
        status: "complete",
        findings: Enum.filter(values, &is_binary/1),
        notes: for({:note, text} <- values, do: text),
        unverifiable: for({:unverifiable, text} <- values, do: text)
      })
    else
      outcome(row, {:error, "invalid check return"})
    end
  end

  defp outcome(row, {:complete, _}), do: outcome(row, {:error, "invalid check return"})

  defp outcome(row, {status, reason}),
    do: Map.merge(row, %{status: to_string(status), reason: reason})

  defp base(%Check{} = check),
    do:
      Map.merge(Map.take(check, [:id, :name, :scope, :resource]), %{
        status: "not_run",
        reason: nil,
        findings: [],
        notes: [],
        unverifiable: [],
        started_at: nil,
        finished_at: nil,
        resumed: false
      })

  defp skipped(check, reason), do: Map.put(base(check), :reason, reason)

  defp resume!(nil, _checks, _fingerprint, _context), do: %{}

  defp resume!(previous, checks, fingerprint, context) do
    previous = previous |> Jason.encode!() |> Jason.decode!()
    encoded_context = context |> Jason.encode!() |> Jason.decode!()
    ids = Enum.map(checks, & &1.id)
    rows = previous["checks"]

    valid =
      previous["schema_version"] == 1 and previous["fingerprint"] == fingerprint and
        previous["context"] == encoded_context and is_list(rows) and length(rows) == length(ids) and
        Enum.all?(rows, &valid_resume_row?/1) and
        Enum.sort(Enum.map(rows, & &1["id"])) == Enum.sort(ids)

    unless valid,
      do: raise(ArgumentError, "invalid or incompatible audit resume; run a fresh audit")

    Map.new(rows, &{&1["id"], &1})
  end

  defp valid_resume_row?(row) when is_map(row) do
    row["status"] in ~w(complete timeout error not_run) and
      Enum.all?(~w(findings notes unverifiable), fn field ->
        is_list(row[field]) and Enum.all?(row[field], &is_binary/1)
      end) and
      (row["status"] != "complete" or
         (valid_time?(row["started_at"]) and valid_time?(row["finished_at"])))
  end

  defp valid_resume_row?(_), do: false

  defp valid_time?(value) when is_binary(value),
    do: match?({:ok, _, 0}, DateTime.from_iso8601(value))

  defp valid_time?(_), do: false

  defp restore(previous, check) do
    Enum.reduce(
      ~w(status reason findings notes unverifiable started_at finished_at)a,
      base(check),
      fn key, row -> Map.put(row, key, previous[to_string(key)]) end
    )
    |> Map.put(:resumed, true)
    |> Map.update!(:started_at, &parse_time/1)
    |> Map.update!(:finished_at, &parse_time/1)
  end

  defp parse_time(value) do
    {:ok, at, 0} = DateTime.from_iso8601(value)
    at
  end

  @doc "Build and configuration identity, hashed without exposing configuration values."
  @spec fingerprint() :: String.t()
  def fingerprint do
    modules = Application.spec(:ixway, :modules) || []

    code =
      Enum.map(Enum.sort(modules), fn module ->
        {module, if(Code.ensure_loaded?(module), do: module.module_info(:md5))}
      end)

    {code, Application.get_all_env(:ixway) |> Enum.sort()}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp bound!(opts, name, default, range) do
    value = Keyword.get(opts, name, default)
    unless is_integer(value) and value in range, do: raise(ArgumentError, "invalid #{name}")
    value
  end
end
