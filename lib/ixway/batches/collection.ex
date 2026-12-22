defmodule Ixway.Batches.Collection do
  @moduledoc """
  Explicit, bounded collection of compatible gateway submissions on one key.

  A cohort seals when its pending item count reaches the target or its oldest
  collection deadline arrives. Later arrivals form another cohort. Paused,
  cancelled and expired batches never fill a cohort. Release removes only the
  collection hold: economic planning, key authority and capacity still apply.
  These remain separate gateway calls, not a provider-native or GPU batch.
  """
  import Ecto.Query
  alias Ixway.Batches.{Batch, Item}
  alias Ixway.Repo
  alias Ixway.Routing.ControlState

  @doc "Checks the collection policy and its compatibility with the submission."
  @spec valid?(params :: map()) :: boolean()
  def valid?(
        %{"queue" => %{"min_items" => count, "max_wait_seconds" => seconds} = policy} = params
      ) do
    is_integer(count) and count in 2..100 and is_integer(seconds) and seconds in 1..300 and
      seconds < Map.get(params, "expires_in_seconds", 86_400) and map_size(policy) == 2 and
      Map.get(params, "execution", %{}) in [%{}, %{"mode" => "gateway"}] and
      length(Enum.uniq_by(params["requests"], &signature/1)) == 1
  end

  def valid?(params), do: not Map.has_key?(params, "queue")

  @doc "Derives the grouping key and collection bounds from the virtual key and request constraints."
  @spec attributes(key_id :: String.t(), params :: map()) :: map()
  def attributes(key_id, %{"queue" => policy, "requests" => [first | _]}) do
    key =
      {key_id, signature(first), policy}
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    %{
      queue_policy: policy,
      collection_key: key,
      collect_until: DateTime.add(DateTime.utc_now(), policy["max_wait_seconds"])
    }
  end

  def attributes(_key_id, _params), do: %{}

  defp signature(request),
    do: {request["path"], request["body"]["model"], Map.get(request, "headers", %{})}

  @doc "Rechecks the collection under the scheduling lock and decides whether the batch can proceed."
  @spec prepare(batch :: Batch.t(), now :: DateTime.t()) :: :ready | {:snooze, pos_integer()}
  def prepare(batch, now \\ DateTime.utc_now()) do
    {:ok, result} =
      ControlState.transact("batch:scheduling", fn state ->
        {state, prepare_current(Repo.get!(Batch, batch.id), now)}
      end)

    result
  end

  defp prepare_current(%{paused_at: paused}, _now) when not is_nil(paused), do: {:snooze, 5}
  defp prepare_current(%{collect_until: nil}, _now), do: :ready
  defp prepare_current(%{released_at: released}, _now) when not is_nil(released), do: :ready

  defp prepare_current(batch, now) do
    peers =
      Repo.all(
        from b in Batch,
          join: i in Item,
          on: i.batch_id == b.id,
          join: j in Oban.Job,
          on: j.id == i.job_id,
          where:
            b.collection_key == ^batch.collection_key and is_nil(b.released_at) and
              is_nil(b.paused_at) and is_nil(b.cancelled_at) and b.expires_at > ^now and
              i.state == "pending" and
              j.state in ["available", "scheduled", "retryable", "executing"],
          group_by: [b.id, b.collect_until],
          select: %{id: b.id, deadline: b.collect_until, count: count(i.id)}
      )

    deadline =
      peers |> Enum.map(& &1.deadline) |> Enum.min(DateTime, fn -> batch.collect_until end)

    count = peers |> Enum.map(& &1.count) |> Enum.sum()

    if count >= batch.queue_policy["min_items"] or DateTime.compare(deadline, now) != :gt do
      ids = Enum.map(peers, & &1.id)
      Repo.update_all(from(b in Batch, where: b.id in ^ids), set: [released_at: now])
      wake(ids, now)
      :ready
    else
      {:snooze, max(1, min(5, DateTime.diff(deadline, now)))}
    end
  end

  @doc "Advance sleeping pending jobs; Oban's staging poll owns their execution."
  @spec wake(batch_ids :: [String.t()], now :: DateTime.t()) :: :ok
  def wake(ids, now) do
    jobs = from i in Item, where: i.batch_id in ^ids and i.state == "pending", select: i.job_id

    Repo.update_all(
      from(j in Oban.Job,
        where: j.id in subquery(jobs) and j.state in ["scheduled", "retryable"]
      ),
      set: [scheduled_at: now]
    )

    :ok
  end
end
