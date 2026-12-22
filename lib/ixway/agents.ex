defmodule Ixway.Agents do
  @moduledoc """
  Headless Lemieux sessions for internal analysis (ADR-0108).

  This is the host lifecycle bridge, not an agent loop. Native Lemieux options,
  tools, providers and hooks pass through; Lemieux owns requests, tool execution,
  stop feedback and limits. Ixway owns ephemeral storage and caller cancellation.
  Oban remains the durable scheduling/retry authority outside each session.
  """
  alias Lemieux.Session

  @supervisor Ixway.Agents.Supervisor

  @doc "Runs one prompt in a temporary session; defaults to one tool-free request."
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(prompt, opts) do
    {timeout, opts} = Keyword.pop(opts, :timeout_ms, :timer.minutes(5))
    {emit, opts} = Keyword.pop(opts, :emit, fn _event -> :ok end)
    table = :ets.new(__MODULE__, [:public, :set])

    options =
      [
        tools: [],
        host_tools: [],
        max_turns: 1,
        max_requests: 1,
        context_window: nil,
        system: nil,
        cwd: "/",
        environment: Ixway.Agents.Environment,
        provider_limiter: nil,
        # Both of these state a Lemieux default rather than inherit it.
        # `tool_output_bytes` is the ceiling every tool result is cut to,
        # beneath whatever a tool declares for itself, and upstream's
        # default has moved from 30KB to 120KB; a seam whose point is a
        # restricted session should not follow that silently.
        tool_output_bytes: 65_536,
        # `provider_retry` is ADR-0108 decision 6, now that the library has
        # a setting for it. Lemieux re-sends a request that failed before
        # producing output — twice, waiting the provider's own retry-after
        # when it names one — and that retry spends the single request
        # `max_requests` allows, so the budget refuses it and the budget's
        # stop reason replaces the provider's. A 429 carrying
        # `retry-after: 17` became a 17-second block and then a
        # `{:budget, …}` stop where the extraction worker needed
        # `{:rate_limited, 17}`. Oban is the retry authority out here; a
        # caller that wants the in-session one passes `provider_retry:` and
        # owns the request budget that pays for it.
        provider_retry: false
      ]
      |> Keyword.merge(opts)
      |> Keyword.merge(
        supervisor: @supervisor,
        subscriber: self(),
        store: {Ixway.Agents.Memory, table}
      )

    try do
      with {:ok, session} <- Lemieux.start_session(options) do
        run_session(session, prompt, emit, timeout)
      end
    after
      :ets.delete(table)
    end
  end

  defp run_session(session, prompt, emit, timeout) do
    id = Session.id(session)
    monitor = Process.monitor(session)
    owner = self()
    # Subscribers are deliberately not owners in Lemieux. Bind the temporary
    # invocation to its LiveView task/Oban worker so a killed caller cannot spend.
    {:ok, guard} =
      Task.Supervisor.start_child(Lemieux.Supervisor.task_supervisor(@supervisor), fn ->
        owner_ref = Process.monitor(owner)
        session_ref = Process.monitor(session)

        receive do
          {:DOWN, ^owner_ref, :process, ^owner, _} -> terminate(session)
          {:DOWN, ^session_ref, :process, ^session, _} -> :ok
        end
      end)

    try do
      with :ok <- Session.prompt(session, prompt) do
        await(session, id, monitor, emit, System.monotonic_time(:millisecond) + timeout)
      end
    after
      terminate(session)
      Process.demonitor(monitor, [:flush])
      Process.exit(guard, :kill)
      flush(id)
    end
  end

  defp await(session, id, monitor, emit, deadline) do
    receive do
      {:lemieux, ^id, {:finished, reason} = event} ->
        emit.(event)
        {:ok, Map.put(Session.snapshot(session), :reason, reason)}

      {:lemieux, ^id, event} ->
        emit.(event)
        await(session, id, monitor, emit, deadline)

      {:DOWN, ^monitor, :process, ^session, reason} ->
        {:error, {:session_exit, reason}}
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  defp terminate(session) do
    DynamicSupervisor.terminate_child(Lemieux.Supervisor.session_supervisor(@supervisor), session)
  end

  defp flush(id) do
    receive do
      {:lemieux, ^id, _} -> flush(id)
    after
      0 -> :ok
    end
  end

  @doc "The final assistant text in a completed session."
  @spec text(map()) :: String.t()
  def text(%{entries: entries}) do
    entries
    |> Enum.filter(&(&1.type == :assistant))
    |> List.last()
    |> case do
      nil ->
        ""

      entry ->
        Enum.map_join(entry.payload["content"] || [], "", fn
          %{"type" => "text", "text" => text} -> text
          _ -> ""
        end)
    end
  end
end
