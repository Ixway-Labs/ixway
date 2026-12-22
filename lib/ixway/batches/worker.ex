defmodule Ixway.Batches.Worker do
  @moduledoc "One durable batch item, with an atomic dispatch claim and no ambiguous replay."
  use Oban.Worker, queue: :inference_batch, max_attempts: 2
  import Ecto.Query
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Cipher, Client, Collection, Dequeue, Item, Queue, Scheduler}
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.Settings
  alias Ixway.Repo

  @impl true
  def timeout(_job), do: 310_000

  @impl true
  def perform(%Oban.Job{args: %{"item_id" => id}, attempt: attempt}) do
    case Repo.get(Item, id) do
      nil ->
        :ok

      %{state: "running"} = item when attempt > 1 ->
        finish(item, "interrupted", nil, "worker_lost_after_claim")

      %{state: "pending"} = item ->
        prepare(item)

      _terminal ->
        :ok
    end
  end

  defp prepare(item) do
    batch = Repo.get!(Batch, item.batch_id)

    result = prepare(item, batch)
    if result == :ok, do: Queue.changed(batch.key_id)
    result
  end

  defp prepare(item, batch) do
    cond do
      batch.cancelled_at != nil ->
        finish_pending(item, "cancelled")

      DateTime.compare(batch.expires_at, DateTime.utc_now()) != :gt ->
        finish_pending(item, "expired")

      not Settings.value!("routing.batches_enabled") ->
        {:snooze, 60}

      true ->
        authenticate_and_execute(item, batch)
    end
  end

  defp authenticate_and_execute(item, batch) do
    with {:ok, token} <- Cipher.open(batch.credential, batch.id <> ":credential"),
         {:ok, key} <- Keys.authenticate(token),
         true <- key.id == batch.key_id,
         {:ok, request} <- Cipher.open(item.payload, item.id <> ":payload") do
      ready =
        with true <- Batches.accepts_requests?(key, %{"requests" => [request]}),
             :ready <- Collection.prepare(batch),
             do: Scheduler.prepare(item, Repo.get!(Batch, batch.id), request)

      case ready do
        false -> {:snooze, 60}
        :ready -> claim_and_execute(item, batch, token, request)
        {:snooze, seconds} -> {:snooze, seconds}
      end
    else
      {:error, :authority_unavailable} -> {:snooze, 5}
      _ -> finish_pending(item, "unauthorized")
    end
  end

  defp claim_and_execute(item, batch, token, request) do
    case Dequeue.claim(item) do
      :claimed ->
        Queue.changed(batch.key_id)
        execute(item, batch, token, request)

      :wait ->
        {:snooze, 1}

      :gone ->
        :ok
    end
  end

  defp execute(item, batch, token, request) do
    timeout =
      min(DateTime.diff(batch.expires_at, DateTime.utc_now(), :millisecond), 300_000)

    case Keys.authenticate(token) do
      {:ok, %{id: id}} when id == batch.key_id ->
        if timeout > 0,
          do: execute_client(item, token, request, timeout),
          else: finish(item, "expired", nil, nil)

      {:error, :authority_unavailable} ->
        Repo.update_all(from(i in Item, where: i.id == ^item.id and i.state == "running"),
          set: [state: "pending", updated_at: DateTime.utc_now()]
        )

        {:snooze, 5}

      _ ->
        finish(item, "unauthorized", nil, "authority_revoked_before_dispatch")
    end
  end

  defp execute_client(item, token, request, timeout) do
    client = Application.get_env(:ixway, __MODULE__, [])[:client] || Client

    case client.execute(request, token, item.id, timeout) do
      {:ok, %{"status" => 429, "dispatch_rejected" => true}} ->
        Repo.update_all(from(i in Item, where: i.id == ^item.id and i.state == "running"),
          set: [state: "pending", updated_at: DateTime.utc_now()]
        )

        {:snooze, 5}

      {:ok, %{"status" => status} = result} ->
        state = if status in 200..299, do: "completed", else: "failed"
        finish(item, state, result, nil)

      {:error, reason} ->
        finish(item, "interrupted", nil, Atom.to_string(reason))
    end
  end

  defp finish_pending(item, state) do
    Repo.update_all(from(i in Item, where: i.id == ^item.id and i.state == "pending"),
      set: [state: state, payload: nil, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp finish(item, state, result, error) do
    encrypted = if result, do: Cipher.seal(result, item.id <> ":result")

    Repo.update_all(from(i in Item, where: i.id == ^item.id and i.state == "running"),
      set: [
        state: state,
        result: encrypted,
        payload: nil,
        error: error,
        updated_at: DateTime.utc_now()
      ]
    )

    :ok
  end
end
