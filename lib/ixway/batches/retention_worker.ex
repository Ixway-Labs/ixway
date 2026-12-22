defmodule Ixway.Batches.RetentionWorker do
  @moduledoc "Expire pending items, erase terminal credentials, and bound encrypted result retention."
  use Oban.Worker, queue: :default, max_attempts: 2
  import Ecto.Query
  alias Ixway.Batches.{Batch, Item, NativeWorker}
  alias Ixway.Repo
  @impl true
  def perform(%Oban.Job{}) do
    now = DateTime.utc_now()

    orphaned =
      from i in Item,
        left_join: j in Oban.Job,
        on: j.id == i.job_id,
        where: is_nil(j.id) or j.state in ["discarded", "cancelled", "completed"],
        select: i.id

    finalize_native(now)
    recover_native(orphaned, now)
    native = from b in Batch, where: fragment("?->>'mode' = 'native'", b.execution), select: b.id

    Repo.update_all(
      from(i in Item,
        where:
          i.batch_id not in subquery(native) and i.id in subquery(orphaned) and
            i.state in ["pending", "running"]
      ),
      set: [state: "interrupted", error: "worker_terminated", payload: nil, updated_at: now]
    )

    expired = from b in Batch, where: b.expires_at <= ^now, select: b.id

    Repo.update_all(
      from(i in Item,
        where:
          i.batch_id not in subquery(native) and i.batch_id in subquery(expired) and
            i.state == "pending"
      ),
      set: [state: "expired", payload: nil, updated_at: now]
    )

    live = from i in Item, where: i.state in ["pending", "running"], select: i.batch_id

    Repo.update_all(
      from(b in Batch,
        where: not is_nil(b.credential) or not is_nil(b.native_config),
        where: b.id not in subquery(live)
      ),
      set: [credential: nil, native_config: nil]
    )

    cutoff = DateTime.add(now, -7 * 86_400)
    Repo.delete_all(from b in Batch, where: b.inserted_at < ^cutoff)

    Repo.delete_all(
      from p in Ixway.Routing.Plan, where: p.inserted_at < ^DateTime.add(now, -30 * 86_400)
    )

    :ok
  end

  # A crash after the last item commit can leave no live child to select for
  # job recovery. A pending native expiry must also settle the parent and its
  # children together, even if its job is paused or missing.
  defp finalize_native(now) do
    live =
      from i in Item,
        where: i.batch_id == parent_as(:batch).id and i.state in ["pending", "running"]

    Repo.all(
      from b in Batch,
        as: :batch,
        where: b.execution["mode"] == "native",
        where:
          (b.execution["state"] == "pending" and b.expires_at <= ^now) or
            (b.execution["state"] == "processing" and not exists(subquery(live))),
        order_by: b.inserted_at,
        select: struct(b, [:id, :execution]),
        limit: 100
    )
    |> Enum.each(&NativeWorker.finalize_retained/1)
  end

  defp recover_native(orphaned, now) do
    ids =
      Repo.all(
        from i in Item,
          join: b in Batch,
          on: b.id == i.batch_id,
          where:
            i.id in subquery(orphaned) and i.state in ["pending", "running"] and
              fragment("?->>'mode' = 'native'", b.execution) and
              b.inserted_at > ^DateTime.add(now, -7 * 86_400),
          distinct: b.id,
          select: b.id,
          limit: 100
      )

    Enum.each(ids, &recover_batch(&1, orphaned))
  end

  defp recover_batch(id, orphaned) do
    Repo.transaction(fn ->
      batch = Repo.one(from b in Batch, where: b.id == ^id, lock: "FOR UPDATE")

      if batch && batch.execution["state"] in ~w(pending submitting processing) &&
           Repo.exists?(
             from i in Item,
               where:
                 i.batch_id == ^id and i.state in ["pending", "running"] and
                   i.id in subquery(orphaned)
           ) do
        job = %{batch_id: id} |> NativeWorker.new() |> Oban.insert!()
        Repo.update_all(from(i in Item, where: i.batch_id == ^id), set: [job_id: job.id])
      end
    end)
  end
end
