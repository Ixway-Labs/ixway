defmodule Ixway.Observe.DerivePressure do
  @moduledoc """
  A short-lived snapshot of the wait at the head of Oban's ready Derive queue.

  Auto mode samples off the Writer. Only the same indexed head Oban could
  claim is read. Two successive samples switch modes. An unavailable
  sample or an expired snapshot selects individual jobs.
  """

  use GenServer

  alias Ixway.Observe.DeriveBatch
  alias Ixway.Repo

  @poll_ms 500
  @pressure_seconds 0.75
  @valid_ms 1_500

  @doc "Starts the sampler for the age of ready derivation jobs."
  @spec start_link(term()) :: GenServer.on_start() | :ignore
  def start_link(_opts) do
    if Application.get_env(:ixway, DeriveBatch) == :auto do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    else
      :ignore
    end
  end

  @doc "Whether a recent database sample supports grouping already-ready turns."
  @spec active?() :: boolean()
  def active? do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> false
      snapshot -> fresh?(:atomics.get(snapshot, 1), System.monotonic_time(:millisecond))
    end
  end

  @impl GenServer
  def init([]) do
    snapshot = :atomics.new(1, signed: true)
    :persistent_term.put(__MODULE__, snapshot)
    send(self(), :sample)
    {:ok, {snapshot, {false, 0}}}
  end

  @impl GenServer
  def handle_info(:sample, {snapshot, streak}) do
    {active, _count} = next = transition(streak, pressure())
    expires = if active, do: System.monotonic_time(:millisecond) + @valid_ms, else: 0
    :atomics.put(snapshot, 1, expires)
    Process.send_after(self(), :sample, @poll_ms)
    {:noreply, {snapshot, next}}
  end

  @doc false
  @spec fresh?(integer(), integer()) :: boolean()
  def fresh?(expires, now), do: expires != 0 and now < expires

  @doc false
  @spec transition({boolean(), 0 | 1}, boolean() | :unavailable) :: {boolean(), 0 | 1}
  def transition(_state, :unavailable), do: {false, 0}
  def transition({current, _count}, current), do: {current, 0}
  def transition({_current, 1}, signal), do: {signal, 0}
  def transition({current, 0}, _signal), do: {current, 1}

  defp pressure do
    case Repo.query(
           """
           SELECT scheduled_at <= (statement_timestamp() AT TIME ZONE 'UTC') -
             ($1::double precision * interval '1 second')
           FROM oban_jobs
           WHERE queue = 'derive' AND state = 'available'
           ORDER BY priority, scheduled_at, id
           LIMIT 1
           """,
           [@pressure_seconds],
           timeout: 200,
           queue: false
         ) do
      {:ok, %{rows: [[old?]]}} -> old?
      {:ok, %{rows: []}} -> false
      {:error, _reason} -> :unavailable
    end
  end
end
