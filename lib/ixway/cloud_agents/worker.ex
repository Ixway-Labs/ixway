defmodule Ixway.CloudAgents.Worker do
  @moduledoc """
  Runs the provider lifecycle outside the inference router. Only the initial
  durable claim may create an agent. After a crash or ambiguous response, the
  worker reads the stable agent ID and never issues a second create.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 5,
    unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]

  alias Ixway.CloudAgents
  alias Ixway.CloudAgents.{Client, Run}

  @observe_seconds 3_600
  @settle_seconds 120

  @impl true
  def perform(%Oban.Job{args: %{"id" => id}, inserted_at: inserted_at}) do
    case CloudAgents.next(id) do
      {:ok, :stop} ->
        :ok

      {:ok, :dispatch} ->
        case CloudAgents.dispatch(id) do
          {:ok, :observe} -> poll(inserted_at, @observe_seconds)
          {:ok, :stop} -> :ok
        end

      {:ok, {:observe, key, run}} ->
        read_remote(key, run, inserted_at)
    end
  end

  defp read_remote(key, %{run_id: nil} = run, started_at),
    do: observe(run.id, key, Client.reconcile(key, run.id), started_at)

  defp read_remote(key, run, started_at) do
    if run.cancel_requested_at && not CloudAgents.terminal?(run.state) do
      # Confirmation belongs to the run status. A competing completion may win.
      Client.cancel(key, run.id, run.run_id)
    end

    case Client.status(key, run.id, run.run_id) do
      {:ok, _} = outcome ->
        observe(run.id, key, outcome, started_at)

      {:error, _} = error ->
        # A terminal result remains terminal if a later read is unavailable.
        if CloudAgents.terminal?(run.state),
          do: settle(run.id, key, run.run_id, started_at),
          else: observe(run.id, key, error, started_at)
    end
  end

  defp observe(id, key, {:ok, %{remote_status: status, run_id: run_id} = remote}, started_at) do
    state = Run.state_for(status)

    with :ok <- record(id, Map.merge(remote, %{state: state, reason: nil})) do
      if CloudAgents.terminal?(state),
        do: settle(id, key, run_id, started_at),
        else: poll(started_at, @observe_seconds)
    end
  end

  defp observe(id, _key, _, started_at) do
    with :ok <- record(id, %{state: "unknown", reason: "remote_unconfirmed"}) do
      poll(started_at, @observe_seconds)
    end
  end

  defp settle(id, key, run_id, started_at) do
    case Client.usage(key, id, run_id) do
      nil -> poll(started_at, @settle_seconds)
      counts -> record(id, %{usage: counts})
    end
  end

  defp poll(started_at, span) do
    if DateTime.diff(DateTime.utc_now(), started_at) < span, do: {:snooze, 10}, else: :ok
  end

  defp record(id, attrs) do
    case CloudAgents.record(id, attrs) do
      {:ok, _run} -> :ok
      {:error, :not_found} -> :ok
    end
  end
end
