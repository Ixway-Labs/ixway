defmodule Ixway.Observe.StoredResponseLoader do
  @moduledoc """
  Fills `Ixway.Gateway.StoredResponses` from the request ledger, on each node.

  At boot, and then hourly, it reads the whole window newest first and stops
  at the configured number of ids. Every thirty seconds it reads the requests
  that completed since shortly before its last successful read, which is how
  a response served by another node arrives here. The hourly pass picks up
  what that misses: native batch results, and rows written late.

  Only ids, project ids and times are read. A request or reply that said
  `store: false`, and one served by a backend whose replies are not recorded
  (`Ixway.Gateway.StoredResponses.records?/1`), is left out. Requests settled
  before Ixway kept the `store: false` marker count as stored. When Postgres
  is unavailable the table keeps what it has and the read is tried again.
  """

  use GenServer
  require Logger

  alias Ixway.Gateway.{Registry, StoredResponses}
  alias Ixway.Repo

  @refresh_ms :timer.seconds(30)
  @full_every_ms :timer.hours(1)

  # Settlement is asynchronous, so a row can be written minutes after the
  # request it describes completed.
  @overlap_s 300

  @page 2_000
  @timeout_ms 15_000

  @columns """
  SELECT id, requested_at, project_id, served_response_id, served_item_ids
  FROM gateway_requests
  WHERE ingress_dialect = 'responses' AND served_response_id IS NOT NULL
    AND backend_id IS NOT NULL AND backend_id <> ALL($1)
    AND COALESCE(routing_decision #>> '{feature_values,responses_store}', 'true') <> 'false'
  """

  # `upstream_started_at IS NOT NULL` matches the partial index on
  # `completed_at`; native batches have none and wait for the full pass.
  @recent @columns <>
            """
              AND upstream_started_at IS NOT NULL AND completed_at >= $2
            ORDER BY completed_at DESC LIMIT $3
            """

  # One day at a time, so no single statement walks a month of a busy ledger.
  @window @columns <>
            """
              AND requested_at >= $2 AND (requested_at, id) < ($3, $4)
            ORDER BY requested_at DESC, id DESC LIMIT $5
            """

  @last_id <<255::8, -1::120>>

  @doc "Starts the process that keeps this node's stored-response record filled."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    if Application.get_env(:ixway, :warm_caches, true), do: send(self(), :refresh)
    {:ok, %{since: nil, full_at: nil, load: Keyword.get(opts, :load, &load/1)}}
  end

  @impl true
  def handle_info(:refresh, state) do
    state = refresh(state)
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, state}
  end

  # The recent read comes first and stands alone, so a full pass that keeps
  # failing cannot stop other nodes' replies from arriving.
  defp refresh(state) do
    started = DateTime.utc_now()

    state =
      if read(fn -> load_recent(state.since || started) end),
        do: %{state | since: started},
        else: state

    now = System.monotonic_time(:millisecond)
    due? = is_nil(state.full_at) or now - state.full_at >= @full_every_ms
    if due? and read(fn -> state.load.(started) end), do: %{state | full_at: now}, else: state
  end

  defp read(load) do
    load.()
    true
  rescue
    _exception in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Stored-response record not refreshed; this node keeps the ids it has")
      false
  end

  @doc "Reads the window up to `at`, newest first, and returns how many ids it offered."
  @spec load(at :: DateTime.t()) :: non_neg_integer()
  def load(at \\ DateTime.utc_now()) do
    %{max_ids: max_ids, window_days: days} = StoredResponses.limits()
    window(naive(at), naive(DateTime.add(at, -days, :day)), @last_id, unrecorded(), max_ids, 0)
  end

  defp window(before, oldest, id, unrecorded, max_ids, count) do
    day = NaiveDateTime.add(before, -1, :day)
    since = Enum.max([day, oldest], NaiveDateTime)
    params = [unrecorded, since, before, id, @page]
    rows = Repo.query!(@window, params, timeout: @timeout_ms).rows
    count = count + put(rows)

    cond do
      count >= max_ids ->
        count

      length(rows) == @page ->
        [id, before | _rest] = List.last(rows)
        window(before, oldest, id, unrecorded, max_ids, count)

      NaiveDateTime.after?(since, oldest) ->
        window(since, oldest, <<0::128>>, unrecorded, max_ids, count)

      true ->
        count
    end
  end

  @doc "Reads requests completed since shortly before `since`, and returns how many ids it offered."
  @spec load_recent(since :: DateTime.t()) :: non_neg_integer()
  def load_recent(since) do
    since = since |> DateTime.add(-@overlap_s, :second) |> naive()
    params = [unrecorded(), since, StoredResponses.limits().max_ids]
    put(Repo.query!(@recent, params, timeout: @timeout_ms).rows)
  end

  defp put(rows) do
    Enum.reduce(rows, 0, fn [_id, at, project_id, response_id, item_ids], count ->
      ids = [response_id | item_ids || []]
      StoredResponses.put(ids, project_id, DateTime.from_naive!(at, "Etc/UTC"))
      count + length(ids)
    end)
  end

  defp unrecorded,
    do: for(backend <- Registry.backends(), not StoredResponses.records?(backend), do: backend.id)

  defp naive(at), do: at |> DateTime.to_naive() |> Map.update!(:microsecond, &usec/1)
  defp usec({microseconds, _precision}), do: {microseconds, 6}
end
