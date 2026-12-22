defmodule Ixway.Batches.Queue do
  @moduledoc """
  Scoped durable-work metadata, direct inspection and audited submission actions.

  Reads select no credentials, prompts or results. Scope and search constrain
  SQL before the 2,000 active-request cap. Direct inspection and recent outcomes
  have separate bounds; finishing never hides a selected record. Only complete,
  unfiltered operations snapshots project global turns. A clipped snapshot withholds turn positions:
  an incomplete population cannot establish who is ahead. Within a complete
  snapshot, turns simulate Dequeue's least-recently-served key rotation, with
  one turn per native group. They predict claims, never completion or engine
  batching. New arrivals and concurrent workers may change the next snapshot.
  """
  import Ecto.Query
  alias Ixway.{Access, Batches, Commands, Repo}
  alias Ixway.Batches.{Batch, Collection, Dequeue, Item, Visibility}
  alias Ixway.Operator.Settings
  alias Ixway.Routing.ControlState

  @limit 2_000
  @lanes ~w(ready collecting scheduled running paused attention)a

  @doc "Checks whether the current scope can inspect the operations queue."
  @spec readable?(scope :: struct() | nil) :: boolean()
  def readable?(scope) do
    Access.pass(fn ->
      Access.allowed?(scope, :operator_read) and Access.allowed?(scope, :people_read) and
        Access.read_population(scope) == :org and
        Enum.all?(Ixway.Execution.deployment_projects(), fn project ->
          project.status != "active" or Access.allowed?(scope, :query_read, project.id)
        end)
    end)
  end

  @doc "Returns the current operations view with the default queue filters."
  @spec snapshot(scope :: struct(), now :: DateTime.t()) :: {:ok, map()} | {:error, :forbidden}
  def snapshot(scope, now \\ DateTime.utc_now()), do: browse(scope, :operations, %{}, now)

  @doc "Local invalidation after a durable batch change. Only subscribers to its key receive it."
  @spec changed(String.t()) :: :ok
  def changed(key_id) do
    Commands.after_commit(fn ->
      Phoenix.PubSub.local_broadcast(Ixway.PubSub, topic(key_id), :personal_queue_changed)
    end)
  end

  @doc "Reconcile the personal board's subscriptions against current verified custody."
  @spec subscribe_mine(scope :: Ixway.Accounts.Scope.t() | nil, previous :: MapSet.t(String.t())) ::
          MapSet.t(String.t())
  def subscribe_mine(scope, previous) do
    current = MapSet.new(Repo.all(from k in Visibility.keys(scope, :mine), select: k.id))

    for id <- MapSet.difference(previous, current),
        do: Phoenix.PubSub.unsubscribe(Ixway.PubSub, topic(id))

    for id <- MapSet.difference(current, previous),
        do: Phoenix.PubSub.subscribe(Ixway.PubSub, topic(id))

    current
  end

  defp topic(key_id), do: "jobs:key:" <> key_id

  @doc "A bounded board, recent outcomes and a direct inspector, all constrained in SQL."
  @spec browse(struct(), Visibility.audience(), map(), DateTime.t()) ::
          {:ok, map()} | {:error, atom()}
  def browse(scope, audience, opts, now \\ DateTime.utc_now()) do
    if admitted?(scope, audience) do
      base = metadata_query(scope, audience, now)
      query = base |> filters(opts, now) |> where([item: i], i.state in ["pending", "running"])
      rows = Repo.all(limit(query, ^(@limit + 1)), timeout: 2_000)
      clipped = length(rows) > @limit
      rows = Enum.take(rows, @limit) |> decorate(now)
      complete = audience == :operations and not filtered?(opts) and not clipped
      turns = project_turns(rows, not complete)
      rows = Enum.map(rows, &Map.put(&1, :turn, turns[&1.id]))
      selection = selection(base, opts, now)

      control =
        case selection do
          %{kind: :batch, rows: [first | _]} -> Visibility.control(scope, first.key_id, audience)
          _ -> :permission
        end

      {:ok,
       %{
         at: now,
         clipped: clipped,
         order_complete: complete,
         filtered: filtered?(opts),
         enabled: Settings.value!("routing.batches_enabled"),
         lanes: Map.new(@lanes, &{&1, cards(rows, &1, audience)}),
         item_count: length(rows),
         recent: recent(base, opts, now),
         selection: selection,
         control: control,
         result_readable: result_readable?(scope, audience, selection),
         projects: if(audience == :project, do: Visibility.projects(scope), else: []),
         oldest:
           rows
           |> Enum.filter(&(&1.state == "pending"))
           |> Enum.map(& &1.inserted_at)
           |> Enum.min(DateTime, fn -> nil end),
         expiring:
           Enum.count(
             rows,
             &(&1.state == "pending" and DateTime.diff(&1.expires_at, now) in 1..300)
           ),
         attention: Enum.count(rows, &(&1.lane == :attention))
       }}
    else
      {:error, :forbidden}
    end
  end

  defp result_readable?(scope, :mine, %{rows: [first | _]}),
    do: Visibility.result_readable?(scope, first.key_id)

  defp result_readable?(_, _, _), do: false

  defp admitted?(scope, :operations), do: readable?(scope)

  defp admitted?(scope, mode) when mode in [:mine, :project],
    do: match?(%{actor_type: :human}, Access.current(scope))

  defp admitted?(_, _), do: false

  defp metadata_query(scope, audience, now) do
    from(i in Item,
      as: :item,
      join: b in Batch,
      as: :batch,
      on: b.id == i.batch_id,
      join: k in subquery(Visibility.keys(scope, audience)),
      as: :key,
      on: k.id == type(b.key_id, :binary_id),
      join: p in Ixway.Execution.Project,
      on: p.id == k.project_id,
      left_join: a in Ixway.Execution.App,
      on: a.id == k.application_id,
      left_join: t in "inference_batch_turns",
      on: t.key_id == type(b.key_id, :binary_id),
      left_join: j in Oban.Job,
      as: :job,
      on: j.id == i.job_id,
      order_by: [asc_nulls_first: t.served_at, asc: b.inserted_at, asc: b.id, asc: i.position],
      select: %{
        id: i.id,
        batch_id: b.id,
        name: b.name,
        key_id: b.key_id,
        key_name: k.name,
        project_id: k.project_id,
        project_name: p.name,
        project_status: p.status,
        application_name: a.name,
        custom_id: i.custom_id,
        model: i.requested_model,
        state: i.state,
        error: i.error,
        position: i.position,
        inserted_at: b.inserted_at,
        updated_at: i.updated_at,
        expires_at: b.expires_at,
        cancelled_at: b.cancelled_at,
        paused_at: b.paused_at,
        collection_key: b.collection_key,
        collect_until: b.collect_until,
        released_at: b.released_at,
        queue_policy: b.queue_policy,
        dispatch_now_at: b.dispatch_now_at,
        scheduled_at: i.scheduled_at,
        schedule: i.schedule,
        execution: b.execution,
        served_at: t.served_at,
        job_state: j.state,
        job_scheduled_at: j.scheduled_at,
        result_available: not is_nil(i.result)
      }
    )
    |> select_merge(^%{ready: Dequeue.eligibility(now)})
  end

  defp filters(query, opts, now) do
    query
    |> filter_project(opts["project"])
    |> filter_search(opts["q"])
    |> filter_lane(opts["lane"], now)
  end

  defp filter_project(query, id) when id in [nil, "", []], do: query

  defp filter_project(query, raw) do
    ids = for value <- List.wrap(raw), {:ok, id} <- [Ecto.UUID.cast(value)], do: id
    where(query, [key: k], k.project_id in ^ids)
  end

  defp filter_search(query, raw) when is_binary(raw) do
    case String.trim(raw) |> String.slice(0, 128) do
      "" -> query
      value -> search(query, "%" <> String.replace(value, ["\\", "%", "_"], &"\\#{&1}") <> "%")
    end
  end

  defp filter_search(query, _), do: query

  defp search(query, pattern),
    do:
      where(
        query,
        [item: i, batch: b, key: k],
        ilike(b.name, ^pattern) or ilike(i.custom_id, ^pattern) or
          ilike(i.requested_model, ^pattern) or
          ilike(k.name, ^pattern) or ilike(fragment("?::text", b.id), ^pattern)
      )

  defp filtered?(opts), do: Enum.any?(~w(q lane project), &(opts[&1] not in [nil, ""]))

  defp filter_lane(query, lane, _now) when lane in [nil, "", []], do: query

  defp filter_lane(query, raw, now) do
    lanes = List.wrap(raw)
    ready = Dequeue.eligibility(now)
    # Match lane/2's precedence, including cancellation before running.
    filter =
      dynamic(
        [item: i, batch: b, job: j],
        fragment(
          "CASE WHEN ? IS NOT NULL THEN 'attention' WHEN ? = 'running' THEN 'running' WHEN ? IS NULL OR ? IN ('cancelled','discarded','completed') OR ? <= ? THEN 'attention' WHEN ? IS NOT NULL THEN 'paused' WHEN ? IS NOT NULL AND ? IS NULL THEN 'collecting' WHEN ? THEN 'ready' WHEN ? > ? OR ? > ? THEN 'scheduled' ELSE 'attention' END",
          b.cancelled_at,
          i.state,
          j.state,
          j.state,
          b.expires_at,
          ^now,
          b.paused_at,
          b.collect_until,
          b.released_at,
          ^ready,
          i.scheduled_at,
          ^now,
          j.scheduled_at,
          ^now
        ) in ^lanes
      )

    where(query, ^filter)
  end

  defp decorate(rows, now),
    do:
      Enum.map(rows, fn row ->
        row
        |> Map.put(:lane, lane(row, now))
        |> Map.put(:wake_at, wake_at(row, now))
        |> Map.put(:turn, nil)
      end)

  defp selection(base, %{"batch" => id}, now) when is_binary(id) and id != "" do
    rows =
      case Ecto.UUID.cast(id) do
        {:ok, uuid} ->
          base
          |> where([batch: b], b.id == ^uuid and b.inserted_at > ^DateTime.add(now, -7, :day))
          |> exclude(:order_by)
          |> order_by([item: i], i.position)
          |> limit(101)
          |> Repo.all(timeout: 2_000)

        _ ->
          []
      end

    %{
      kind: :batch,
      id: id,
      rows: decorate(Enum.take(rows, 100), now),
      clipped: length(rows) > 100
    }
  end

  defp selection(base, %{"group" => key}, now) when is_binary(key) and byte_size(key) == 64 do
    rows =
      base
      |> where(
        [batch: b, item: i],
        b.collection_key == ^key and is_nil(b.released_at) and
          is_nil(b.cancelled_at) and is_nil(b.paused_at) and b.expires_at > ^now and
          i.state == "pending"
      )
      |> filter_lane("collecting", now)
      |> limit(^(@limit + 1))
      |> Repo.all(timeout: 2_000)

    %{
      kind: :group,
      id: key,
      rows: decorate(Enum.take(rows, @limit), now),
      clipped: length(rows) > @limit
    }
  end

  defp selection(_, _, _), do: nil

  defp recent(base, opts, now) do
    active = from i in Item, where: i.state in ["pending", "running"], select: i.batch_id

    ids =
      base
      |> filters(Map.delete(opts, "lane"), now)
      |> exclude(:select)
      |> exclude(:order_by)
      |> where(
        [batch: b],
        b.inserted_at > ^DateTime.add(now, -7, :day) and b.id not in subquery(active)
      )
      |> group_by([batch: b], b.id)
      |> order_by([item: i], desc: max(i.updated_at))
      |> limit(20)
      |> select([batch: b], b.id)
      |> Repo.all(timeout: 2_000)

    base
    |> where([batch: b], b.id in ^ids)
    |> limit(2_000)
    |> Repo.all(timeout: 2_000)
    |> decorate(now)
    |> Enum.group_by(& &1.batch_id)
    |> Enum.map(fn {id, rows} ->
      %{
        id: id,
        first: hd(rows),
        count: length(rows),
        counts: Enum.frequencies_by(rows, & &1.state),
        finished_at: rows |> Enum.map(& &1.updated_at) |> Enum.max(DateTime)
      }
    end)
    |> Enum.sort_by(& &1.finished_at, {:desc, DateTime})
  end

  defp lane(%{state: state}, _now) when state not in ["pending", "running"], do: :finished
  defp lane(%{cancelled_at: at}, _now) when not is_nil(at), do: :attention
  defp lane(%{state: "running"}, _now), do: :running

  defp lane(%{job_state: state}, _now) when state in [nil, "cancelled", "discarded", "completed"],
    do: :attention

  defp lane(row, now) do
    if DateTime.compare(row.expires_at, now) != :gt, do: :attention, else: pending_lane(row, now)
  end

  defp pending_lane(%{paused_at: at}, _now) when not is_nil(at), do: :paused

  defp pending_lane(%{collect_until: at, released_at: nil}, _now) when not is_nil(at),
    do: :collecting

  defp pending_lane(%{ready: true}, _now), do: :ready

  defp pending_lane(row, now) do
    if wake_at(row, now), do: :scheduled, else: :attention
  end

  defp wake_at(row, now) do
    [row.scheduled_at, row.job_scheduled_at]
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(DateTime.compare(&1, now) == :gt))
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp project_turns(_rows, true), do: %{}

  defp project_turns(rows, false) do
    ready = Enum.filter(rows, &(&1.lane == :ready))
    keys = ready |> Enum.map(& &1.key_id) |> Enum.uniq()

    queues =
      ready
      |> Enum.uniq_by(&turn_id/1)
      |> Enum.group_by(& &1.key_id)

    # zip-longest over each key's FIFO: the initial key order is the database's
    # least-recently-served order, then each claim moves its key to the tail.
    positions =
      keys
      |> Enum.flat_map(fn key ->
        queues[key] |> Enum.with_index() |> Enum.map(fn {row, round} -> {round, row} end)
      end)
      |> Enum.sort_by(fn {round, _row} -> round end)
      |> Enum.with_index(1)
      |> Map.new(fn {{_round, row}, index} -> {turn_id(row), index} end)

    Map.new(ready, &{&1.id, positions[turn_id(&1)]})
  end

  defp turn_id(%{execution: %{"mode" => "native"}, batch_id: id}), do: {:native, id}
  defp turn_id(row), do: {:gateway, row.id}

  defp cards(rows, lane, audience) do
    rows
    |> Enum.filter(&(&1.lane == lane))
    |> Enum.group_by(&card_id(&1, lane, audience))
    |> Enum.map(fn {id, members} ->
      first = hd(members)
      deadlines = Enum.map(members, & &1.collect_until) |> Enum.reject(&is_nil/1)

      %{
        id: id,
        lane: lane,
        first: first,
        members: members,
        count: length(members),
        turn: first.turn,
        deadline: if(deadlines != [], do: Enum.min(deadlines, DateTime)),
        batch_ids: members |> Enum.map(& &1.batch_id) |> Enum.uniq()
      }
    end)
    |> Enum.sort_by(fn card ->
      {card.turn || @limit + 1,
       DateTime.to_unix(card.first.wake_at || card.first.inserted_at, :microsecond),
       DateTime.to_unix(card.first.inserted_at, :microsecond), card.first.batch_id,
       card.first.position, card.id}
    end)
  end

  defp card_id(row, lane, audience) when audience in [:mine, :project] and lane != :collecting,
    do: "submission-" <> row.batch_id

  defp card_id(row, lane, _audience), do: card_id(row, lane)

  defp card_id(row, :collecting), do: "collection-" <> row.collection_key
  defp card_id(%{execution: %{"mode" => "native"}, batch_id: id}, _), do: "native-" <> id
  defp card_id(row, lane) when lane in [:paused, :attention], do: "batch-" <> row.batch_id
  defp card_id(row, _), do: row.id

  @doc "Audited per-submission work controls; custody/project authority is rechecked under lock."
  @spec command(struct(), String.t(), atom(), Visibility.audience()) :: :ok | {:error, atom()}
  def command(scope, id, action, audience \\ :operations)
      when action in [:pause, :resume, :run_now, :cancel] do
    Commands.run(
      scope,
      &can_change?(&1, id, audience),
      fn -> change_batch(id, action) end,
      fn -> {:error, :forbidden} end,
      %{action: "batch_queue_#{action}", resource: id}
    )
  end

  defp can_change?(scope, id, audience) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         key when not is_nil(key) <-
           Repo.one(
             from b in Batch,
               join: k in subquery(Visibility.keys(scope, audience)),
               on: k.id == type(b.key_id, :binary_id),
               where: b.id == ^uuid,
               select: b.key_id
           ) do
      Visibility.control(scope, key, audience) == :ok
    else
      _ -> false
    end
  end

  defp change_batch(id, action) do
    {:ok, result} =
      ControlState.transact("batch:scheduling", fn state ->
        {state, change_current(Repo.get(Batch, id), action)}
      end)

    result
  end

  defp change_current(nil, _), do: {:error, :not_found}

  defp change_current(batch, :cancel) do
    case Batches.cancel(batch.key_id, batch.id) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp change_current(batch, action) do
    now = DateTime.utc_now()

    pending =
      Repo.exists?(from i in Item, where: i.batch_id == ^batch.id and i.state == "pending")

    if pending and is_nil(batch.cancelled_at) and DateTime.compare(batch.expires_at, now) == :gt do
      fields = changes(action, now, batch)
      Repo.update_all(from(b in Batch, where: b.id == ^batch.id), set: fields)

      if action == :run_now do
        Repo.update_all(from(i in Item, where: i.batch_id == ^batch.id and i.state == "pending"),
          set: [scheduled_at: nil, schedule: nil]
        )
      end

      if action != :pause, do: Collection.wake([batch.id], now)
      changed(batch.key_id)
      :ok
    else
      {:error, :not_pending}
    end
  end

  defp changes(:pause, now, _batch), do: [paused_at: now]
  defp changes(:resume, _now, _batch), do: [paused_at: nil]

  defp changes(:run_now, now, batch),
    do: [
      paused_at: nil,
      released_at: if(batch.collection_key, do: batch.released_at || now),
      dispatch_now_at: now
    ]
end
