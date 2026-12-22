defmodule Ixway.Execution.Ingest do
  @moduledoc "Admission and drain controls for the application telemetry lane."

  alias Ixway.Execution.Ingest.{Producer, Progress}

  @doc "Submits decoded spans and their byte count to the project’s bounded ingest lane."
  @spec enqueue(Ixway.Execution.Project.t(), [map()], non_neg_integer()) ::
          :ok | {:error, atom()}
  def enqueue(project, spans, bytes), do: Producer.enqueue(project, spans, bytes)

  @doc "Waits for the work accepted at entry to settle or the timeout to elapse."
  @spec sync(timeout()) :: :ok | {:error, :timeout}
  def sync(timeout \\ 30_000) do
    target = Progress.accepted()
    deadline = System.monotonic_time(:millisecond) + timeout
    await(target, deadline)
  end

  defp await(target, deadline) do
    cond do
      Progress.settled() >= target ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        {:error, :timeout}

      true ->
        Process.sleep(10)
        await(target, deadline)
    end
  end
end
