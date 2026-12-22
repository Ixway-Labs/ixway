defmodule Ixway.Batches.Dequeue do
  @moduledoc """
  Serialized least-recently-served virtual-key turns across gateways. The oldest
  ready item of the least recently served key may claim; future scheduled items
  do not hold a turn. A turn is charged only on a successful durable claim, even
  if the gateway subsequently refuses capacity. This is fairness by request,
  not token cost, and virtual keys are attribution boundaries, not organizations.
  Oban remains responsible for wakeups and worker concurrency.
  """
  import Ecto.Query
  alias Ixway.Batches.{Batch, Item}
  alias Ixway.Repo
  alias Ixway.Routing.ControlState

  @doc "Tries to claim the item on its key’s turn under the shared scheduling lock."
  @spec claim(Item.t(), DateTime.t()) :: :claimed | :wait | :gone
  def claim(item, now \\ DateTime.utc_now()) do
    # Share the placement lock: a sibling cannot transition to running between
    # joint snapshot and persistence, leaving its old reservation unaccounted.
    {:ok, result} =
      ControlState.transact("batch:scheduling", fn state ->
        {state, claim_turn(item, now)}
      end)

    result
  end

  defp claim_turn(item, now) do
    {:ok, result} =
      ControlState.transact("batch:dequeue", fn state ->
        result = select_item(Repo.one(from q in ready_query(now), limit: 1), item, now)

        {state, result}
      end)

    result
  end

  @doc "The authoritative eligible claim order before a turn is consumed."
  @spec ready_query(now :: DateTime.t()) :: Ecto.Query.t()
  def ready_query(now) do
    eligible = eligibility(now)

    from i in Item,
      as: :item,
      join: b in Batch,
      as: :batch,
      on: b.id == i.batch_id,
      left_join: t in "inference_batch_turns",
      on: t.key_id == type(b.key_id, :binary_id),
      join: j in Oban.Job,
      as: :job,
      on: j.id == i.job_id,
      where: ^eligible,
      order_by: [
        asc_nulls_first: t.served_at,
        asc: b.inserted_at,
        asc: b.id,
        asc: i.position
      ],
      select: {i.id, b.key_id}
  end

  @doc "Shared metadata predicate for claim eligibility and queue projections."
  @spec eligibility(now :: DateTime.t()) :: Ecto.Query.dynamic_expr()
  def eligibility(now) do
    dynamic(^pending_item(now) and ^available_batch(now) and ^available_worker(now))
  end

  defp pending_item(now) do
    dynamic(
      [item: i],
      i.state == "pending" and (is_nil(i.scheduled_at) or i.scheduled_at <= ^now)
    )
  end

  defp available_batch(now) do
    dynamic(
      [batch: b],
      is_nil(b.cancelled_at) and b.expires_at > ^now and
        is_nil(b.paused_at) and (is_nil(b.collect_until) or not is_nil(b.released_at))
    )
  end

  defp available_worker(now) do
    dynamic(
      [job: j],
      j.state in ["available", "executing", "scheduled", "retryable"] and
        (j.state in ["available", "executing"] or j.scheduled_at <= ^now)
    )
  end

  defp select_item({id, key_id}, %{id: id} = item, now), do: take(item, key_id, now)

  defp select_item(_, item, _) do
    case Repo.get(Item, item.id) do
      %{state: "pending"} -> :wait
      _ -> :gone
    end
  end

  defp take(item, key_id, now) do
    {count, _} =
      Repo.update_all(
        from(i in Item,
          join: b in Batch,
          on: b.id == i.batch_id,
          where:
            i.id == ^item.id and i.state == "pending" and is_nil(b.cancelled_at) and
              b.expires_at > ^now
        ),
        set: [state: "running", updated_at: now]
      )

    if count == 1 do
      %{rows: [[served_at]]} = Repo.query!("SELECT clock_timestamp() AT TIME ZONE 'UTC'")
      served_at = DateTime.from_naive!(served_at, "Etc/UTC")

      Repo.insert_all(
        "inference_batch_turns",
        [%{key_id: Ecto.UUID.dump!(key_id), served_at: served_at}],
        conflict_target: [:key_id],
        on_conflict: [set: [served_at: served_at]]
      )

      :claimed
    else
      :gone
    end
  end
end
