defmodule Ixway.Routing.Intelligence.State do
  @moduledoc """
  Durable-to-ETS judgment projection, off the request path. Boot, committed
  judgment notifications and a sixty-second sweep converge clustered nodes.
  Task publications are source-ordered; answer escalations are monotonic.
  Only completed live evidence is projected; offline evidence never changes routing.
  Tests opt into refresh within their SQL sandbox.

  A `kind` judgment (ADR-0287) projects twice from one publication: its
  exact-ask evidence, and the session's carried label, which each node
  derives locally (`payloads/1`) so a judgment is still one broadcast.
  """
  use GenServer
  import Ecto.Query
  alias Ixway.Gateway.Routing.{SystemOne, SystemOne.Cache, TaskIntent}
  alias Ixway.Repo
  alias Ixway.Routing.Intelligence.{Judgment, Policy}
  @topic "ixway:routing:system_one"
  @task_supervisor Ixway.Routing.Intelligence.TaskSupervisor
  @id_floor "00000000-0000-0000-0000-000000000000"
  @cursor_floor {~U[1970-01-01 00:00:00.000000Z], @id_floor}
  @repair_page 500

  @doc "Starts the per-node judgment projection and refresh listener."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Publishes one committed live judgment to this node and its peers."
  @spec publish(Judgment.t()) :: :ok
  def publish(%Judgment{source: "live", verdict: verdict, archived_at: nil} = row)
      when verdict in ["ready", "escalate"] do
    payload = evidence(row)
    start = System.monotonic_time(:microsecond)
    put(expand(payload))

    Ixway.Metrics.observe(
      "ixway_system_one_stage_seconds",
      [stage: "local_publication_ms", purpose: row.purpose],
      (System.monotonic_time(:microsecond) - start) / 1_000_000
    )

    Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {:latch, payload})
  end

  def publish(%Judgment{}), do: :ok

  @doc "Reloads the local serving projection from durable judgments."
  @spec refresh() :: :ok
  def refresh do
    refresh_all()
    :ok
  end

  defp refresh_all do
    owner = Process.whereis(Cache)

    query =
      from j in Judgment,
        where:
          j.source == "live" and j.verdict in ["ready", "escalate"] and is_nil(j.archived_at),
        order_by: [j.source_requested_at, j.request_id]

    {:ok, cursor} =
      Repo.transaction(fn ->
        query
        |> Repo.stream(max_rows: 500)
        |> Enum.each(fn row ->
          project(row)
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
        where: j.source == "live" and j.verdict in ["ready", "escalate"],
        where: j.updated_at > ^at or (j.updated_at == ^at and j.id > ^id),
        order_by: [asc: j.updated_at, asc: j.id],
        limit: @repair_page

    query
    |> Repo.all()
    |> Enum.reduce({at, id}, fn row, _cursor ->
      project(row)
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
          where: j.source == "live" and j.verdict in ["ready", "escalate"] and j.id > ^id,
          order_by: [asc: j.id],
          limit: @repair_page
      )

    Enum.each(rows, fn row -> project(row) end)

    case List.last(rows) do
      nil -> @id_floor
      row -> row.id
    end
  end

  defp latest_cursor do
    Repo.one(
      from j in Judgment,
        where:
          j.source == "live" and j.verdict in ["ready", "escalate"] and is_nil(j.archived_at),
        order_by: [desc: j.updated_at, desc: j.id],
        limit: 1,
        select: {j.updated_at, j.id}
    )
  end

  @impl true
  def init(_opts) do
    active = Application.get_env(:ixway, :warm_caches, true)
    Phoenix.PubSub.subscribe(Ixway.PubSub, @topic)
    Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:system_one:archives")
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
    put(expand(payload))
    {:noreply, state}
  end

  def handle_info({:archived, id}, state) do
    Cache.remove_campaign(id)
    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, 60_000)
    if state.active, do: send(self(), :refresh)
    {:noreply, state}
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

  defp project(%{archived_at: nil} = row) do
    if expired_kind?(row), do: :ok, else: row |> payloads() |> put()
  end

  defp project(%{campaign_id: id}) when is_binary(id), do: Cache.remove_campaign(id)
  defp project(_), do: :ok

  # A `kind` judgment past the carry lifetime can never be used again; the
  # boot projection and repair walk skip it rather than fill the cache with
  # entries its sweep would only drop (`SystemOne.Cache`).
  defp expired_kind?(%{purpose: "kind", judged_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at, :millisecond) > TaskIntent.carry_ttl_ms()

  defp expired_kind?(_row), do: false

  @doc """
  What one committed judgment puts in a node's cache: its evidence, and for
  a `kind` judgment the session's carried label as well.
  """
  @spec payloads(Judgment.t()) :: [%{key: tuple(), value: map()}]
  def payloads(row), do: row |> evidence() |> expand()

  defp expand(
         %{key: {key_id, session, intent, generation, _ask}, value: %{"kind" => kind}} = payload
       ),
       do: [
         payload,
         %{
           key: TaskIntent.carry_key(key_id, session, intent, generation),
           value: %{"carry" => carry(kind)}
         }
       ]

  defp expand(payload), do: [payload]

  # Decisive outcomes move the accepted label; an uncertain one is only the
  # latest judgment seen (`Cache.merge_carry/2`).
  defp carry(kind) do
    latest =
      Map.take(kind, [
        "judgment_id",
        "reason",
        "label",
        "probability",
        "ask_hash",
        "evaluated_at_ms"
      ])

    base = %{"latest" => latest, "order" => kind["order"]}

    case kind["reason"] do
      nil ->
        Map.merge(base, %{
          "accepted" =>
            Map.take(kind, ["label", "probability", "judgment_id", "ask_hash", "evaluated_at_ms"]),
          "accepted_order" => kind["order"]
        })

      "outside_tasks" ->
        Map.merge(base, %{"accepted" => nil, "accepted_order" => kind["order"]})

      _uncertain ->
        Map.merge(base, %{"accepted" => nil, "accepted_order" => nil})
    end
  end

  defp evidence(row) do
    %{
      key:
        SystemOne.cache_key(
          row.virtual_key_id,
          row.session_id,
          row.intent,
          row.generation,
          row.ask_hash
        ),
      value: %{row.purpose => value(row)}
    }
  end

  defp value(row) do
    %{
      "judgment_id" => row.id,
      "campaign_id" => row.campaign_id,
      "source_request_id" => row.request_id,
      "judge_request_id" => row.judge_request_id,
      "model" => row.returned_model,
      "profile_revision" => row.profile_revision,
      "question_revision" => row.question_revision,
      "answers" => row.answers,
      "verdict" => row.verdict,
      "evaluated_at_ms" => DateTime.to_unix(row.judged_at, :millisecond),
      "order" => [DateTime.to_unix(row.source_requested_at, :microsecond), row.request_id]
    }
    |> Map.merge(kind_value(row))
  end

  # The worker already read the judgment against the profile's tasks and
  # threshold (`Policy.kind/3`): a nil reason is an accepted label.
  defp kind_value(%{purpose: "kind"} = row) do
    {label, probability} = Policy.kind_top(row.answers) || {nil, nil}

    %{
      "reason" => row.reason,
      "label" => if(is_nil(row.reason), do: label),
      "probability" => probability,
      "ask_hash" => row.ask_hash
    }
  end

  defp kind_value(_row), do: %{}

  # Every caller expands a publication first (`expand/1`), so a put is
  # always a list: one payload, or a `kind` judgment's two.
  defp put(payloads) when is_list(payloads), do: Enum.each(payloads, &Cache.put(&1.key, &1.value))
end
