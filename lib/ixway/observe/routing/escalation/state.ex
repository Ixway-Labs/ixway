defmodule Ixway.Observe.Routing.Escalation.State do
  @moduledoc """
  Durable-to-ETS latch projection, off the request path. Boot, committed
  judgment notifications and a sixty-second sweep converge clustered nodes.
  Publications only add latches, so a stale concurrent read cannot undo one.
  Only live escalations are projected; offline evidence never changes routing.
  Tests opt into refresh within their SQL sandbox.
  """
  use GenServer
  import Ecto.Query
  alias Ixway.Gateway.Routing.Escalation.Cache
  alias Ixway.Observe.Routing.Escalation.Judgment
  alias Ixway.Repo
  @topic "ixway:routing:escalation"
  @task_supervisor Ixway.Observe.Routing.Escalation.TaskSupervisor
  @id_floor "00000000-0000-0000-0000-000000000000"
  @cursor_floor {~U[1970-01-01 00:00:00.000000Z], @id_floor}
  @repair_page 500

  @doc "Starts the per-node process that projects durable escalation latches into ETS."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Publishes one committed live escalation to this node and its peers."
  @spec publish(Judgment.t()) :: :ok
  def publish(%Judgment{source: "live", verdict: "escalate"} = row) do
    payload = evidence(row)
    put(payload)
    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:latch, payload})
  end

  def publish(%Judgment{}), do: :ok

  @doc "Loads committed escalation latches into the local serving projection."
  @spec refresh() :: :ok
  def refresh do
    refresh_all()
    :ok
  end

  defp refresh_all do
    owner = Process.whereis(Cache)

    query =
      from j in Judgment,
        where: j.source == "live" and j.verdict == "escalate",
        distinct: [j.session_id, j.intent, j.generation],
        order_by: [j.session_id, j.intent, j.generation, j.judged_at, j.id]

    {:ok, cursor} =
      Repo.transaction(fn ->
        query
        |> Repo.stream(max_rows: 500)
        |> Enum.each(fn row ->
          row |> evidence() |> put()
        end)

        latest_cursor() || @cursor_floor
      end)

    Cache.ready(owner)
    cursor
  end

  @doc false
  @spec repair({DateTime.t(), String.t()}, String.t()) ::
          {{DateTime.t(), String.t()}, String.t()}
  def repair({at, id}, repair_id) do
    {update_cursor, repair_cursor} =
      Repo.transaction(fn ->
        {refresh_since({at, id}), reconcile_after(repair_id)}
      end)
      |> then(fn {:ok, cursors} -> cursors end)

    {update_cursor, repair_cursor}
  end

  defp refresh_since({at, id}) do
    query =
      from j in Judgment,
        where: j.source == "live" and j.verdict == "escalate",
        where: j.updated_at > ^at or (j.updated_at == ^at and j.id > ^id),
        order_by: [asc: j.updated_at, asc: j.id],
        limit: @repair_page

    query
    |> Repo.all()
    |> Enum.reduce({at, id}, fn row, _cursor ->
      row |> evidence() |> put()
      {row.updated_at, row.id}
    end)
  end

  # updated_at is the fast path, not the correctness boundary. Application
  # timestamps can arrive behind that cursor, and a commit can land between
  # the boot projection and cursor read. Every sweep also advances a bounded
  # primary-id walk, so a missed row is found within one complete cycle.
  defp reconcile_after(id) do
    rows =
      Repo.all(
        from j in Judgment,
          where: j.source == "live" and j.verdict == "escalate" and j.id > ^id,
          order_by: [asc: j.id],
          limit: @repair_page
      )

    Enum.each(rows, fn row -> row |> evidence() |> put() end)

    case List.last(rows) do
      nil -> @id_floor
      row -> row.id
    end
  end

  defp latest_cursor do
    Repo.one(
      from j in Judgment,
        where: j.source == "live" and j.verdict == "escalate",
        order_by: [desc: j.updated_at, desc: j.id],
        limit: 1,
        select: {j.updated_at, j.id}
    )
  end

  @impl true
  def init(_opts) do
    active = Application.get_env(:ixway, :warm_caches, true)
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    if active, do: send(self(), :refresh)
    Process.send_after(self(), :sweep, 60_000)

    {:ok,
     %{
       active: active,
       task: nil,
       dirty: false,
       update_cursor: nil,
       repair_cursor: @id_floor
     }}
  end

  @impl true
  def handle_info(:refresh, %{active: false} = state), do: {:noreply, state}

  def handle_info(:refresh, %{task: ref} = state) when is_reference(ref),
    do: {:noreply, %{state | dirty: true}}

  def handle_info(:refresh, state), do: {:noreply, launch(state)}

  def handle_info({:latch, payload}, state) do
    put(payload)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 60_000)
    next = if state.active and is_nil(state.task), do: launch(state), else: state
    {:noreply, next}
  end

  def handle_info({ref, {update_cursor, repair_cursor}}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])

    {:noreply, complete(%{state | update_cursor: update_cursor, repair_cursor: repair_cursor})}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: ref} = state),
    do: {:noreply, complete(state)}

  def handle_info(_message, state), do: {:noreply, state}

  defp launch(state) do
    update_cursor = state.update_cursor
    repair_cursor = state.repair_cursor

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        if update_cursor && Cache.warmed?() do
          repair(update_cursor, repair_cursor)
        else
          {refresh_all(), @id_floor}
        end
      end)

    %{state | task: task.ref}
  end

  defp complete(state) do
    if state.dirty, do: send(self(), :refresh)
    %{state | task: nil, dirty: false}
  end

  defp evidence(row) do
    %{
      session_id: row.session_id,
      intent: row.intent,
      generation: row.generation,
      judgment_id: row.id,
      answer_request_id: row.request_id,
      judged_at: DateTime.to_iso8601(row.judged_at),
      latency_ms: row.latency_ms
    }
  end

  defp put(payload) do
    Cache.put(payload.session_id, payload.intent, payload.generation, %{
      judgment_id: payload.judgment_id,
      answer_request_id: payload.answer_request_id,
      judged_at: payload.judged_at,
      latency_ms: payload.latency_ms
    })
  end
end
