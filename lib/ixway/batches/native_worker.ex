defmodule Ixway.Batches.NativeWorker do
  @moduledoc """
  Durable native batch lifecycle. A create is claimed before HTTP and is never
  replayed after an ambiguous outcome. Known IDs may be polled/cancelled again;
  cancellation retains remote credentials and payloads until results settle.
  Customer revocation stops unsubmitted work and requests cancellation of known
  work, but never discards its eventual billable result. No worker sleeps while
  a provider computes: polling snoozes release Oban concurrency.
  """
  use Oban.Worker, queue: :inference_batch, max_attempts: 20
  import Ecto.Query
  alias Ixway.Access
  alias Ixway.Batches
  alias Ixway.Batches.{Batch, Cipher, Dequeue, Item, Native, Queue}
  alias Ixway.Batches.Native.Settlement
  alias Ixway.Gateway.Keys
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Routing.ControlState
  alias Ixway.Security.Credentials

  @impl true
  def perform(%Oban.Job{args: %{"batch_id" => id}}) do
    case Repo.get(Batch, id) do
      nil -> :ok
      batch -> run(batch) |> tap(fn _ -> Queue.changed(batch.key_id) end)
    end
  end

  @doc "Records cancellation while preserving any in-flight results for settlement."
  @spec cancel(Batch.t()) :: :ok
  def cancel(batch) do
    Repo.transaction(fn ->
      locked = Repo.one!(from b in Batch, where: b.id == ^batch.id, lock: "FOR UPDATE")

      Repo.update_all(from(b in Batch, where: b.id == ^batch.id),
        set: [cancelled_at: DateTime.utc_now(:second)]
      )

      if locked.execution["state"] == "pending",
        do: terminal(locked, "cancelled", "cancelled_before_submit")
    end)

    :ok
  end

  defp run(%{execution: %{"state" => "pending"}} = batch) do
    cond do
      batch.cancelled_at -> terminal(batch, "cancelled", "cancelled_before_submit")
      expired?(batch) -> terminal(batch, "expired", "expired_before_submit")
      batch.paused_at -> {:snooze, 5}
      not Batches.accepts_requests?(nil, %{"execution" => batch.execution}) -> {:snooze, 60}
      true -> prepare(batch)
    end
  end

  defp run(%{execution: %{"state" => "submitting"}} = batch),
    do: terminal(batch, "interrupted", "provider_submit_outcome_unknown")

  defp run(%{execution: %{"state" => "processing"}} = batch) do
    if finalize_completed(batch.id), do: :ok, else: poll(batch)
  end

  defp run(_), do: :ok

  defp prepare(batch) do
    items = items(batch)

    with {:ok, token} <- Cipher.open(batch.credential, batch.id <> ":credential"),
         {:ok, key} <- Keys.authenticate(token),
         true <- key.id == batch.key_id,
         {:ok, config} <- Cipher.open(batch.native_config, batch.id <> ":native_config"),
         {:ok, requests} <- requests(items),
         {:ok, current} <-
           Native.prepare(key, %{
             "execution" => Map.take(batch.execution, ~w(mode backend)),
             "requests" => requests
           }),
         true <- current == config do
      case claim(batch, hd(items), key, requests, config) do
        :claimed ->
          submit(
            %{batch | execution: Map.put(batch.execution, "state", "submitting")},
            config,
            requests
          )

        :wait ->
          {:snooze, 1}

        :gone ->
          :ok

        :refused ->
          terminal(batch, "unauthorized", "native_admission_refused")
      end
    else
      {:error, :authority_unavailable} -> {:snooze, 5}
      _ -> terminal(batch, "unauthorized", "native_admission_refused")
    end
  end

  defp claim(batch, first, key, requests, config) do
    outcome =
      ControlState.transact("batch:scheduling", fn state ->
        {state, claim_locked(batch, first, key, requests, config)}
      end)

    case outcome do
      {:ok, :claimed} ->
        Queue.changed(batch.key_id)
        :claimed

      {:ok, result} ->
        result

      {:error, :refused} ->
        :refused
    end
  end

  defp claim_locked(batch, first, key, requests, config) do
    locked = Repo.one!(from b in Batch, where: b.id == ^batch.id, lock: "FOR UPDATE")

    if locked.cancelled_at || expired?(locked) || locked.execution["state"] != "pending" do
      :gone
    else
      if locked.paused_at, do: :wait, else: take_turn(batch, first, key, requests, config)
    end
  end

  defp take_turn(batch, first, key, requests, config) do
    case Dequeue.claim(first) do
      :claimed ->
        if Native.authorize(key, requests, config) != :ok, do: Repo.rollback(:refused)

        update_execution(batch, %{
          "state" => "submitting",
          "submitted_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

        Repo.update_all(from(i in Item, where: i.batch_id == ^batch.id and i.state == "pending"),
          set: [state: "running", updated_at: DateTime.utc_now()]
        )

        :claimed

      result ->
        result
    end
  end

  defp submit(batch, config, requests) do
    dispatch = fn create ->
      with :ok <- dispatch_authority(batch.id, config, requests),
           do: checkpoint_create(batch.id, create)
    end

    case Native.adapter(config).submit(config, requests, dispatch) do
      {:ok, _remote} ->
        {:snooze, 30}

      {:error, :superseded} ->
        :ok

      {:error, :cancelled_before_dispatch} ->
        terminal(batch, "cancelled", "cancelled_before_submit")

      {:error, :expired_before_dispatch} ->
        terminal(batch, "expired", "expired_before_submit")

      {:error, reason} when reason in [:authority_revoked, :native_admission_refused] ->
        terminal(batch, "unauthorized", "authority_revoked_before_dispatch")

      {:error, :provider_rejected} ->
        terminal(batch, "failed", "provider_rejected")

      _ ->
        terminal(batch, "interrupted", "provider_submit_outcome_unknown")
    end
  end

  # Native submission has multiple remote creates. Reload effective authority
  # before each one; a gateway lease or the pre-upload key is not a new paid
  # reservation. Rate admission was already charged by claim/5. Commit this
  # check before HTTP, and retain uploaded IDs if later dispatch is refused.
  defp checkpoint_create(id, create) do
    Repo.transact(
      fn ->
        # Fence only the submitting worker and its recovery. An operator can
        # revoke authority or request cancellation while the provider is slow.
        with true <- submit_lock?(id),
             :ok <- submittable(Repo.get!(Batch, id)),
             {:ok, checkpoint} <- create.() do
          update_execution(%{id: id}, checkpoint_changes(checkpoint))
          {:ok, checkpoint}
        else
          false -> {:error, :superseded}
          error -> error
        end
      end,
      timeout: 60_000
    )
  end

  defp checkpoint_changes(%{"provider_id" => _} = checkpoint),
    do: Map.put(checkpoint, "state", "processing")

  defp checkpoint_changes(checkpoint), do: checkpoint

  defp submit_lock?(id) do
    %{rows: [[acquired]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 197))", [id])

    acquired
  end

  defp submittable(batch) do
    cond do
      batch.execution["state"] != "submitting" -> {:error, :superseded}
      batch.cancelled_at -> {:error, :cancelled_before_dispatch}
      expired?(batch) -> {:error, :expired_before_dispatch}
      true -> :ok
    end
  end

  defp dispatch_authority(id, config, requests) do
    case Repo.transact(fn ->
           Access.lock!()
           batch = Repo.one!(from b in Batch, where: b.id == ^id, lock: "FOR UPDATE")
           authorize_dispatch(batch, config, requests)
         end) do
      {:ok, :authorized} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp authorize_dispatch(batch, config, requests) do
    with :ok <- submittable(batch), do: authorize_current_key(batch, config, requests)
  end

  defp authorize_current_key(batch, config, requests) do
    with true <-
           Batches.accepts_requests?(
             nil,
             %{"execution" => batch.execution},
             Settings.current_resolution("routing.batches_enabled")
           ),
         {:ok, token} <- Cipher.open(batch.credential, batch.id <> ":credential"),
         {[{key, true}], _started} <- Keys.load_projection([batch.key_id]),
         true <- key.key_hash == Keys.hash_token(token),
         true <-
           is_nil(key.authority_valid_until) or
             DateTime.after?(key.authority_valid_until, DateTime.utc_now()),
         {:ok, current} <-
           Native.prepare(key, %{
             "execution" => Map.take(batch.execution, ~w(mode backend)),
             "requests" => requests
           }),
         true <- current == config,
         :ok <- Native.check(key, requests, config),
         do: {:ok, :authorized},
         else: (_ -> {:error, :authority_revoked})
  end

  defp poll(batch) do
    case Cipher.open(batch.native_config, batch.id <> ":native_config") do
      {:ok, config} -> poll_provider(batch, config)
      _ -> {:snooze, 60}
    end
  end

  defp poll_provider(batch, config) do
    maybe_cancel(batch, config)

    case Native.adapter(config).poll(config, batch.execution) do
      {:done, results} -> complete(batch, config, results)
      _ -> {:snooze, 60}
    end
  end

  defp maybe_cancel(batch, config) do
    # Polling already uses the control plane. Read committed key eligibility
    # here as at create, including expiry and replacement of the original key.
    current =
      with {:ok, token} <- Cipher.open(batch.credential, batch.id <> ":credential"),
           {:ok, _cached} <- Keys.authenticate(token),
           {[{key, true}], _} <- Keys.load_projection([batch.key_id]),
           do: key.key_hash == Keys.hash_token(token)

    known_revoked? = current not in [true, {:error, :authority_unavailable}]

    if (not is_nil(batch.cancelled_at) or expired?(batch) or known_revoked?) and
         batch.execution["cancel_sent"] != true do
      case Native.adapter(config).cancel(config, batch.execution) do
        {:ok, _} -> update_execution(batch, %{"cancel_sent" => true})
        _ -> :ok
      end
    end
  end

  defp complete(batch, config, results) do
    items = items(batch)
    results = Credentials.redact_term(results, Native.secret_values(config))
    wanted = MapSet.new(items, & &1.custom_id)
    ids = Enum.map(results, & &1["custom_id"])

    valid =
      length(ids) == length(Enum.uniq(ids)) and
        Enum.all?(ids, &MapSet.member?(wanted, &1))

    if valid do
      by_id = Map.new(results, &{&1["custom_id"], &1})

      outcomes = Enum.map(items, &reconcile(batch, &1, config, by_id[&1.custom_id]))

      if Enum.all?(outcomes, &(&1 == :ok)) and finalize_completed(batch.id),
        do: :ok,
        else: {:snooze, 60}
    else
      update_execution(batch, %{"result_error" => "duplicate_or_unknown_custom_id"})
      {:snooze, 60}
    end
  end

  defp reconcile(_batch, %{state: state}, _config, _result) when state != "running", do: :ok

  defp reconcile(batch, item, config, result) do
    case checkpoint_result(item, result) do
      {:ok, saved} ->
        with :ok <- Settlement.record(batch, item, config, saved) do
          finish(item, saved["state"], saved, nil)
        end

      :missing ->
        # A concurrent poll may have checkpointed a paid result after our read.
        Repo.update_all(
          from(i in Item, where: i.id == ^item.id and i.state == "running" and is_nil(i.result)),
          set: [
            state: "interrupted",
            error: "provider_result_missing",
            payload: nil,
            updated_at: DateTime.utc_now()
          ]
        )

        :ok

      _ ->
        {:error, :result_unavailable}
    end
  end

  defp checkpoint_result(%{result: saved} = item, _result) when is_binary(saved),
    do: Cipher.open(saved, item.id <> ":result")

  defp checkpoint_result(_item, nil), do: :missing

  defp checkpoint_result(item, result) do
    encrypted = Cipher.seal(result, item.id <> ":result")

    Repo.update_all(
      from(i in Item, where: i.id == ^item.id and i.state == "running" and is_nil(i.result)),
      set: [result: encrypted]
    )

    Cipher.open(Repo.get!(Item, item.id).result, item.id <> ":result")
  end

  defp finish(item, state, result, error) do
    encrypted = if result, do: Cipher.seal(result, item.id <> ":result")

    Repo.update_all(
      from(i in Item, where: i.id == ^item.id and i.state in ["pending", "running"]),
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

  defp terminal(batch, state, error) do
    {:ok, result} =
      Repo.transaction(fn ->
        if batch.execution["state"] == "submitting" and not submit_lock?(batch.id) do
          {:snooze, 5}
        else
          terminal_locked(batch, state, error)
        end
      end)

    result
  end

  defp terminal_locked(batch, state, error) do
    current = Repo.one(from b in Batch, where: b.id == ^batch.id, lock: "FOR UPDATE")

    if current && current.execution["state"] == batch.execution["state"] do
      for item <- items(current),
          item.state in ["pending", "running"],
          do: finish(item, state, nil, error)

      update_execution(current, %{"state" => state})
      erase_secrets(current)
    end

    :ok
  end

  @doc false
  @spec finalize_retained(batch :: Batch.t()) :: :ok | boolean()
  def finalize_retained(%{execution: %{"state" => "pending"}} = batch),
    do: terminal(batch, "expired", "expired_before_submit")

  def finalize_retained(%{execution: %{"state" => "processing"}, id: id}),
    do: finalize_completed(id)

  defp finalize_completed(id) do
    live = from i in Item, where: i.batch_id == ^id and i.state in ["pending", "running"]

    {count, _} =
      Repo.update_all(
        from(b in Batch,
          where:
            b.id == ^id and b.execution["state"] == "processing" and not exists(subquery(live))
        ),
        set: [
          execution:
            dynamic([b], fragment("? || ?::jsonb", b.execution, ^%{"state" => "completed"})),
          credential: nil,
          native_config: nil
        ]
      )

    count == 1
  end

  defp erase_secrets(batch) do
    Repo.update_all(from(b in Batch, where: b.id == ^batch.id),
      set: [credential: nil, native_config: nil]
    )
  end

  defp update_execution(batch, changes) do
    # Merge in SQL: cancellation/poll bookkeeping must not overwrite each other.
    Repo.update_all(from(b in Batch, where: b.id == ^batch.id),
      set: [execution: dynamic([b], fragment("? || ?::jsonb", b.execution, ^changes))]
    )
  end

  defp items(batch),
    do: Repo.all(from i in Item, where: i.batch_id == ^batch.id, order_by: i.position)

  defp expired?(batch), do: DateTime.compare(batch.expires_at, DateTime.utc_now()) != :gt

  defp requests(items) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case Cipher.open(item.payload, item.id <> ":payload") do
        {:ok, request} -> {:cont, {:ok, [request | acc]}}
        _ -> {:halt, {:error, :payload_unavailable}}
      end
    end)
  end
end
