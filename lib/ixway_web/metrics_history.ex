defmodule IxwayWeb.MetricsHistory do
  @moduledoc """
  Bounded, node-local recent history for the development LiveDashboard.

  Each configured metric keeps at most 100 datapoints across all its labels.
  Telemetry handlers write directly to an ETS ring, so a busy request stream
  cannot grow the reporter's mailbox. The supervisor owns the table; history
  disappears on restart. This reporter is started only with `:dev_routes`.
  Prometheus and OTLP remain the durable monitoring interfaces.
  """
  use GenServer

  @type datapoint :: %{label: String.t() | nil, measurement: number(), time: integer()}

  @doc "Starts the bounded local metric history for the development dashboard."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "LiveDashboard's history callback."
  @spec metrics_history(metric :: Telemetry.Metrics.t()) :: [datapoint()]
  def metrics_history(metric), do: history(metric)

  @doc "LiveDashboard callback for one snapshot fetched from its selected node."
  @spec metrics_history(metric :: Telemetry.Metrics.t(), snapshot :: map()) :: [datapoint()]
  def metrics_history(metric, snapshot), do: Map.get(snapshot, metric.name, [])

  @doc "All retained metric histories in one bounded read, including on a peer."
  @spec snapshot(server :: GenServer.server()) :: map()
  def snapshot(server \\ __MODULE__), do: GenServer.call(server, :snapshot, 1_000)

  @doc "Reads the retained points for one metric from the selected history process."
  @spec history(metric :: Telemetry.Metrics.t(), server :: GenServer.server()) :: [datapoint()]
  def history(metric, server \\ __MODULE__), do: GenServer.call(server, {:history, metric.name})

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    limit = Keyword.get(opts, :max_points, 100)

    unless is_integer(limit) and limit > 0,
      do: raise(ArgumentError, "max_points must be a positive integer")

    metrics = opts |> Keyword.fetch!(:metrics) |> Enum.group_by(& &1.event_name)
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true, write_concurrency: true])
    id = {__MODULE__, self()}

    :ok =
      :telemetry.attach_many(
        id,
        Map.keys(metrics),
        &__MODULE__.handle_event/4,
        {table, id, metrics, limit}
      )

    {:ok, %{table: table, id: id}}
  end

  @doc false
  @spec handle_event(
          event :: [atom()],
          measurements :: map(),
          metadata :: map(),
          config :: {:ets.table(), term(), map(), pos_integer()}
        ) :: [:ok] | :ok | {:error, :not_found}
  def handle_event(event, measurements, metadata, {table, id, metrics, limit}) do
    for metric <- Map.fetch!(metrics, event) do
      case Phoenix.LiveDashboard.extract_datapoint_for_metric(metric, measurements, metadata) do
        %{measurement: value, label: label} = point
        when is_number(value) and
               (is_nil(label) or (is_binary(label) and byte_size(label) <= 256)) ->
          put(table, metric.name, limit, point)

        _ ->
          :ok
      end
    end
  rescue
    # An event may be racing the owner's shutdown. A killed owner cannot
    # run terminate/2, so its first subsequent event also detaches the handler.
    error in ArgumentError ->
      if :ets.info(table) == :undefined,
        do: :telemetry.detach(id),
        else: reraise(error, __STACKTRACE__)
  end

  defp put(table, name, limit, point) do
    sequence = :ets.update_counter(table, {:cursor, name}, {2, 1}, {{:cursor, name}, 0})
    key = {name, rem(sequence, limit)}
    row = {key, sequence, point}

    unless :ets.insert_new(table, row) do
      # A slower, older event must never overwrite a newer occupant of this
      # slot when concurrent handlers wrap around the ring.
      :ets.select_replace(table, [{{key, :"$1", :_}, [{:<, :"$1", sequence}], [{:const, row}]}])
    end

    :ok
  end

  @impl true
  def handle_call({:history, name}, _from, state) do
    points =
      state.table
      |> :ets.match_object({{name, :_}, :_, :_})
      |> Enum.sort_by(fn {_key, sequence, point} -> {point.time, sequence} end)
      |> Enum.map(fn {_key, _sequence, point} -> point end)

    {:reply, points, state}
  end

  def handle_call(:snapshot, _from, state) do
    snapshot =
      state.table
      |> :ets.tab2list()
      |> Enum.filter(&(tuple_size(&1) == 3))
      |> Enum.group_by(fn {{name, _slot}, _sequence, _point} -> name end)
      |> Map.new(fn {name, rows} ->
        points =
          rows
          |> Enum.sort_by(fn {_key, sequence, point} -> {point.time, sequence} end)
          |> Enum.map(&elem(&1, 2))

        {name, points}
      end)

    {:reply, snapshot, state}
  end

  @impl true
  def terminate(_reason, state), do: :telemetry.detach(state.id)
end
