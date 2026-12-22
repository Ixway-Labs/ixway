defmodule Ixway.Shape.Breaker do
  @moduledoc """
  Node-local shaping circuit breaker. Consecutive failures open the circuit.
  After cooldown one request owns the probe until it reports or its process
  dies. A new generation fences results from before an opening or reset.

  The shaping cache process owns the production ETS table. Ordinary healthy
  requests read the closed generation directly and a success at zero failures
  needs no write.
  """
  alias Ixway.Operator.Settings

  @table __MODULE__

  @doc false
  @spec init() :: :ok
  def init do
    try do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    rescue
      ArgumentError -> :already_started
    end

    :ets.insert_new(@table, closed())
    :ok
  end

  @doc "Claim permission to try shaping and carry its generation through settlement."
  @spec checkout() :: {:ok, reference()} | :open
  def checkout do
    case current() do
      {:state, generation, :closed, _count} ->
        {:ok, generation}

      {:state, _, {:open, at}, _} = row ->
        if System.monotonic_time(:millisecond) - at >= cooldown_ms(), do: probe(row), else: :open

      {:state, _, {:probe, pid}, _} = row ->
        if Process.alive?(pid), do: :open, else: probe(row)
    end
  end

  defp probe(row) do
    generation = make_ref()
    next = {:state, generation, {:probe, self()}, max(0, threshold() - 1)}
    if replace(row, next), do: {:ok, generation}, else: checkout()
  end

  @doc "Admission check for callers which settle the attempt in the same process."
  @spec open?() :: boolean()
  def open?, do: checkout() == :open

  @doc "An explicit success without an attempt token clears the latch."
  @spec record_success() :: :ok
  def record_success, do: reset()

  @doc "Records a successful attempt only if its generation is still current."
  @spec record_success(reference()) :: :ok
  def record_success(generation), do: record(:success, generation)

  @doc "Counts a shaping failure subject to the attempt's generation fence."
  @spec record_failure(reference() | nil) :: :ok
  def record_failure(generation \\ nil), do: record(:failure, generation)

  defp record(outcome, expected) do
    case current() do
      {:state, generation, _, _} when not is_nil(expected) and expected != generation -> :ok
      {:state, _, {:open, _}, _} -> :ok
      {:state, _, {:probe, pid}, _} when pid != self() -> :ok
      {:state, _, :closed, 0} when outcome == :success -> :ok
      row -> update(row, outcome)
    end
  end

  defp update({:state, generation, mode, count} = row, outcome) do
    next =
      case outcome do
        :success ->
          {:state, generation, :closed, 0}

        :failure when mode == :closed ->
          if count + 1 < threshold(),
            do: {:state, generation, :closed, count + 1},
            else: opened(count + 1)

        :failure ->
          opened(threshold())
      end

    if replace(row, next) do
      if match?({:state, _, {:open, _}, _}, next),
        do: :telemetry.execute([:ixway, :shape, :breaker_opened], %{count: 1}, %{})

      :ok
    else
      record(outcome, generation)
    end
  end

  defp replace(row, next) do
    :ets.select_replace(@table, [{row, [], [{:const, next}]}]) == 1
  rescue
    ArgumentError -> false
  end

  defp closed, do: {:state, make_ref(), :closed, 0}

  defp opened(count),
    do: {:state, make_ref(), {:open, System.monotonic_time(:millisecond)}, count}

  @doc "Clear the breaker and fence outstanding attempts."
  @spec reset() :: :ok
  def reset do
    if replace(current(), closed()), do: :ok, else: reset()
  end

  @doc "Returns the current consecutive failure count on this node."
  @spec failures() :: non_neg_integer()
  def failures, do: elem(current(), 3)

  defp current do
    case :ets.lookup(@table, :state) do
      [row] ->
        row

      [] ->
        :ets.insert_new(@table, closed())
        current()
    end
  rescue
    ArgumentError ->
      # Standalone callers can reach the breaker before the application boots.
      case Process.whereis(Ixway.Shape.Cache) do
        nil -> init()
        pid -> GenServer.call(pid, :ensure_breaker)
      end

      current()
  end

  defp threshold, do: Settings.value!("shaping.breaker_threshold")
  defp cooldown_ms, do: Settings.value!("shaping.breaker_cooldown_ms")
end
