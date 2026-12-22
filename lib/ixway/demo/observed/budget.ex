defmodule Ixway.Demo.Observed.Budget do
  @moduledoc """
  Durable conservative reservations shared by workload and analysis.

  Every dispatch consumes its full reservation forever, including failed or
  ambiguous calls. Actual settled cost is a different field, never a refund.
  Stops close admission; already admitted work remains charged and inspectable.
  Monetary units are integer microdollars. Offline tariffs are test inputs only.
  """
  alias Ixway.Demo.Observed.Journal

  @doc "Records the run's admission limits in the durable journal."
  @spec configure(pid(), map()) :: :ok | {:error, term()}
  def configure(journal, limits) do
    Journal.transaction(journal, fn state ->
      case state["budget"] do
        nil ->
          {:ok, :ok,
           Map.put(state, "budget", %{
             "limits" => limits,
             "reservations" => [],
             "stopped" => false,
             "started_at" => System.system_time(:millisecond)
           })}

        %{"limits" => ^limits} ->
          {:ok, :ok, state}

        _ ->
          {:error, :budget_mismatch}
      end
    end)
  end

  @doc "Checks limits and records a reservation before a workload or analysis request leaves the gate."
  @spec reserve(pid(), String.t(), String.t(), non_neg_integer(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def reserve(journal, lane, occurrence, bytes, context \\ %{}) do
    Journal.transaction(journal, fn state ->
      b = Map.fetch!(state, "budget")

      with :ok <- admission(b, lane, bytes),
           :ok <- capacity(b, lane, occurrence) do
        r = reservation(b, lane, occurrence, bytes, context)
        updated = %{b | "reservations" => b["reservations"] ++ [r]}
        {:ok, {:ok, r["id"]}, Map.put(state, "budget", updated)}
      end
    end)
  end

  defp admission(b, lane, bytes) do
    limits = b["limits"]
    cost = limits["request_microdollars"]

    cond do
      b["stopped"] ->
        {:error, :admission_stopped}

      System.system_time(:millisecond) - b["started_at"] >= limits["wall_ms"] ->
        {:error, :run_deadline}

      not is_integer(cost) or cost < 0 ->
        {:error, :unbounded_price}

      lane not in ["workload", "analysis"] ->
        {:error, :unknown_lane}

      bytes > limits["request_bytes"] ->
        {:error, :request_bytes}

      true ->
        :ok
    end
  end

  defp capacity(b, lane, occurrence) do
    limits = b["limits"]
    rows = b["reservations"]
    count = Enum.count(rows, &(&1["lane"] == lane))
    own = Enum.count(rows, &(&1["occurrence"] == occurrence))
    active = Enum.count(rows, &(&1["status"] == "admitted"))

    cond do
      count >= limits[lane <> "_requests"] ->
        {:error, :lane_requests}

      lane == "workload" and own >= limits["occurrence_requests"] ->
        {:error, :occurrence_requests}

      active >= limits["concurrency"] ->
        {:error, :concurrency}

      (length(rows) + 1) * limits["request_microdollars"] > limits["total_microdollars"] ->
        {:error, :exposure}

      true ->
        :ok
    end
  end

  defp reservation(b, lane, occurrence, bytes, context) do
    row = %{
      "id" => Ecto.UUID.generate(),
      "lane" => lane,
      "occurrence" => occurrence,
      "bytes" => bytes,
      "microdollars" => b["limits"]["request_microdollars"],
      "status" => "admitted",
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    Map.merge(row, Map.take(context, ~w(native_session_id attempt_id)))
  end

  @doc "Applies a request receipt to its outstanding reservation."
  @spec settle(pid(), String.t(), map()) :: :ok | {:error, term()}
  def settle(journal, id, receipt) do
    Journal.transaction(journal, &settle_state(&1, id, receipt))
  end

  defp settle_state(state, id, receipt) do
    b = state["budget"]

    if Enum.any?(b["reservations"], &(&1["id"] == id)) do
      rows =
        Enum.map(b["reservations"], &settled_row(&1, id, receipt))

      {:ok, :ok, Map.put(state, "budget", %{b | "reservations" => rows})}
    else
      {:error, :unknown_reservation}
    end
  end

  defp settled_row(%{"id" => id} = row, id, receipt),
    do: Map.merge(row, %{"status" => "observed", "receipt" => receipt})

  defp settled_row(row, _id, _receipt), do: row

  @doc "Closes admission while preserving reservations and settled charges."
  @spec stop(pid()) :: :ok
  def stop(journal), do: set_stopped(journal, true)

  @doc "Reopens admission only when pending reservations have been resolved."
  @spec resume(pid()) :: :ok | {:error, term()}
  def resume(journal) do
    Journal.transaction(journal, fn state ->
      if Enum.any?(state["budget"]["reservations"], &(&1["status"] == "admitted")) do
        {:error, :ambiguous_requests}
      else
        {:ok, :ok, put_in(state, ["budget", "stopped"], false)}
      end
    end)
  end

  defp set_stopped(journal, value) do
    Journal.transaction(journal, fn state ->
      {:ok, :ok, put_in(state, ["budget", "stopped"], value)}
    end)
  end
end
