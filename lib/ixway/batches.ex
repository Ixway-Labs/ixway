defmodule Ixway.Batches do
  @moduledoc """
  Durable asynchronous inference, separate from the synchronous proxy contract.
  Submission is explicit consent to encrypted retention for execution/results.
  The API permits only the submitting virtual key to read or cancel; browser
  custody and project workflow authority are checked by `Ixway.Batches.Queue`. Credentials are encrypted
  separately, never in Oban args, and reauthenticated for every item. Idempotency
  keys are scoped to the key and reject changed payloads. A key may hold at most
  ten unexpired batches, each at most 100 requests and 1 MiB in total.

  Claims persist before execution. A rescued `running` item becomes `interrupted`
  instead of replaying an upstream call with an unknown billing outcome. Results
  and payloads expire after seven days; cancellation removes queued payloads and
  asks Oban to terminate running workers. Provider-side cancellation is best effort.
  """
  import Ecto.Query
  alias Ixway.Batches.{Batch, Cipher, Collection, Item, Native, NativeWorker, Queue, Worker}
  alias Ixway.Batches.RequestHeaders
  alias Ixway.Gateway.{IntentResolution, Keys, Registry, Router}
  alias Ixway.Operator.Settings
  alias Ixway.Repo
  alias Ixway.Security.Keyring

  @paths ~w(/v1/messages /v1/chat/completions /v1/responses)

  @doc "Checks the key and submission limits before queuing durable work with the original credential."
  @spec submit(map(), String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def submit(key, token, params) do
    with true <- Settings.value!("routing.batches_enabled"),
         :ok <- Keyring.require_key(),
         :ok <- validate(params),
         {:ok, authenticated} <- Keys.authenticate(token),
         true <- authenticated.id == key.id,
         true <- authenticated.status != "qualified",
         true <- accepts_requests?(authenticated, params),
         {:ok, native} <- Native.prepare(authenticated, params) do
      with {:ok, _} = result <- persist(authenticated, token, params, native) do
        Queue.changed(key.id)
        result
      end
    else
      false -> {:error, :disabled}
      :error -> {:error, :unauthorized}
      error -> error
    end
  end

  @doc "Whether the current batch acceptance setting covers all declared destinations of a submission."
  @spec accepts_requests?(key :: map() | nil, params :: map()) :: boolean()
  def accepts_requests?(key, params) do
    {:ok, setting} = Settings.resolve("routing.batches_enabled")
    accepts_requests?(key, params, setting)
  end

  @doc false
  @spec accepts_requests?(key :: map() | nil, params :: map(), setting :: Settings.resolved()) ::
          boolean()
  def accepts_requests?(key, params, setting) do
    setting.value and
      (not Settings.automatic_batches?(setting) or supported_submission?(key, params))
  end

  # Native.prepare separately checks the administrator's connection, the key,
  # the request's explicit provider choice and the provider-specific contract.
  defp supported_submission?(_key, %{"execution" => %{"mode" => "native", "backend" => id}}) do
    Registry.batch_provider?(id)
  end

  defp supported_submission?(key, %{"requests" => requests}) do
    requests
    |> Enum.map(& &1["body"]["model"])
    |> Enum.uniq()
    |> Enum.all?(&supported_route?(key, &1))
  end

  # Check declared destinations only. Selecting a strategy here could call a
  # judge before the batch is admitted. Queue execution rechecks key authority.
  defp supported_route?(key, model) do
    case IntentResolution.resolve(model, key) do
      {:ok, %{intent: nil}} ->
        case Registry.model_alias(model) do
          {:ok, model_alias} -> supported_targets?(model_alias.targets)
          :error -> supported_targets?(Router.explicit_candidates(model))
        end

      {:ok, %{intent: intent}} ->
        supported_targets?(intent.targets)

      {:error, _reason} ->
        false
    end
  end

  defp supported_targets?(targets) do
    targets != [] and Enum.all?(targets, &supported_target?/1)
  end

  defp supported_target?(target) do
    Registry.batch_provider?(target.backend)
  end

  defp validate(%{"idempotency_key" => idempotency, "requests" => requests} = params)
       when is_binary(idempotency) and byte_size(idempotency) in 1..128 and is_list(requests) do
    ttl = Map.get(params, "expires_in_seconds", 86_400)

    if length(requests) in 1..100 and byte_size(Jason.encode!(params)) <= 1_048_576 and
         valid_requests?(requests, ttl) and Collection.valid?(params) and
         valid_name?(params) and
         Map.keys(params) -- ~w(idempotency_key requests expires_in_seconds execution queue name) ==
           [],
       do: :ok,
       else: {:error, :invalid_request}
  end

  defp validate(_params), do: {:error, :invalid_request}

  defp valid_name?(%{"name" => name}),
    do: is_binary(name) and byte_size(name) in 1..128 and String.trim(name) != ""

  defp valid_name?(_), do: true

  defp valid_requests?(requests, ttl),
    do:
      is_integer(ttl) and ttl in 1..86_400 and Enum.all?(requests, &valid_request?/1) and
        length(Enum.uniq_by(requests, & &1["custom_id"])) == length(requests)

  defp valid_request?(%{"custom_id" => id, "path" => path, "body" => body} = request)
       when is_binary(id) and byte_size(id) in 1..128 and is_map(body) do
    path in @paths and is_binary(body["model"]) and byte_size(body["model"]) > 0 and
      Map.get(body, "stream", false) == false and Map.get(body, "background", false) == false and
      Map.keys(request) -- ~w(custom_id path body headers) == [] and
      RequestHeaders.valid?(Map.get(request, "headers", %{}))
  end

  defp valid_request?(_request), do: false

  defp persist(key, token, params, native) do
    digest =
      params
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16()

    Repo.transaction(fn ->
      # Serialize admission/idempotency per owner, never per inference request.
      Repo.one!(
        from k in "virtual_keys",
          where: k.id == type(^key.id, :binary_id),
          select: k.id,
          lock: "FOR UPDATE"
      )

      case Repo.get_by(Batch, key_id: key.id, idempotency_key: params["idempotency_key"]) do
        nil -> create(key, token, params, digest, native)
        %{digest: ^digest} = batch -> representation(batch, false)
        _different -> Repo.rollback(:idempotency_conflict)
      end
    end)
  end

  defp create(key, token, params, digest, native) do
    count =
      Repo.aggregate(
        from(b in Batch, where: b.key_id == ^key.id and b.expires_at > ^DateTime.utc_now()),
        :count
      )

    if count >= 10, do: Repo.rollback(:queue_full)
    id = Ecto.UUID.generate()

    batch =
      %Batch{
        id: id,
        key_id: key.id,
        digest: digest,
        idempotency_key: params["idempotency_key"],
        name: params["name"],
        credential: Cipher.seal(token, id <> ":credential"),
        execution:
          if(native, do: Map.merge(params["execution"], %{"state" => "pending"}), else: %{}),
        native_config: if(native, do: Cipher.seal(native, id <> ":native_config")),
        expires_at:
          DateTime.add(DateTime.utc_now(:second), Map.get(params, "expires_in_seconds", 86_400))
      }
      |> struct(Collection.attributes(key.id, params))
      |> Repo.insert!()

    for {request, position} <- Enum.with_index(params["requests"]) do
      item_id = Ecto.UUID.generate()

      item =
        Repo.insert!(%Item{
          id: item_id,
          batch_id: id,
          custom_id: request["custom_id"],
          requested_model: request["body"]["model"],
          position: position,
          payload: Cipher.seal(request, item_id <> ":payload")
        })

      unless native do
        job = %{item_id: item_id} |> Worker.new() |> Oban.insert!()
        item |> Ecto.Changeset.change(job_id: job.id) |> Repo.update!()
      end
    end

    if native do
      job = %{batch_id: id} |> NativeWorker.new() |> Oban.insert!()
      Repo.update_all(from(i in Item, where: i.batch_id == ^id), set: [job_id: job.id])
    end

    if batch.collection_key, do: Collection.prepare(batch)
    representation(Repo.get!(Batch, batch.id), false)
  end

  @doc "Returns a batch summary only when it belongs to the supplied virtual key."
  @spec fetch(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch(key_id, id) do
    with {:ok, batch} <- owned(key_id, id), do: {:ok, representation(batch, false)}
  end

  @doc "Read one result at a time; never assemble 100 maximum-sized results in memory."
  @spec result(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def result(key_id, id, custom_id) do
    with {:ok, batch} <- owned(key_id, id),
         %Item{} = item <- Repo.get_by(Item, batch_id: batch.id, custom_id: custom_id) do
      {:ok, item_json(item, true)}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Requests cancellation of a batch owned by the key while retaining work needed for settlement."
  @spec cancel(String.t(), String.t()) :: {:ok, map()} | {:error, :not_found}
  def cancel(key_id, id) do
    with {:ok, batch} <- owned(key_id, id) do
      result =
        if batch.execution["mode"] == "native" do
          NativeWorker.cancel(batch)
          {:ok, representation(Repo.get!(Batch, id), false)}
        else
          cancel_gateway(batch, id)
        end

      Queue.changed(key_id)
      result
    end
  end

  defp cancel_gateway(batch, id) do
    {:ok, jobs} =
      Repo.transaction(fn ->
        Repo.update_all(from(b in Batch, where: b.id == ^id),
          set: [cancelled_at: DateTime.utc_now(:second), credential: nil]
        )

        jobs =
          Repo.all(
            from i in Item,
              where: i.batch_id == ^id and i.state in ["pending", "running"],
              select: i.job_id
          )

        Repo.update_all(
          from(i in Item, where: i.batch_id == ^id and i.state in ["pending", "running"]),
          set: [state: "cancelled", payload: nil, updated_at: DateTime.utc_now()]
        )

        jobs
      end)

    Ixway.Commands.after_commit(fn -> Enum.each(jobs, &Oban.cancel_job/1) end)
    {:ok, representation(%{batch | cancelled_at: DateTime.utc_now(:second)}, false)}
  end

  # Ownership/status/result reads never need the encrypted execution credential
  # or native configuration. Cancellation reloads execution state under its lock.
  defp owned(key_id, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Batch{} = batch <-
           Repo.one(
             from b in Batch,
               where: b.id == ^uuid and b.key_id == ^key_id,
               select:
                 struct(b, [
                   :id,
                   :key_id,
                   :name,
                   :inserted_at,
                   :execution,
                   :expires_at,
                   :cancelled_at,
                   :queue_policy,
                   :collection_key,
                   :collect_until,
                   :released_at,
                   :paused_at,
                   :dispatch_now_at
                 ])
           ),
         true <- DateTime.diff(DateTime.utc_now(), batch.inserted_at) < 7 * 86_400 do
      {:ok, batch}
    else
      _ -> {:error, :not_found}
    end
  end

  defp representation(batch, results?) do
    items =
      Repo.all(
        from i in Item,
          where: i.batch_id == ^batch.id,
          order_by: i.position,
          select: struct(i, [:id, :custom_id, :state, :error, :scheduled_at, :schedule])
      )

    counts = Enum.frequencies_by(items, & &1.state)

    status =
      cond do
        batch.cancelled_at != nil -> "cancelled"
        Enum.any?(items, &(&1.state in ["pending", "running"])) -> "in_progress"
        true -> "completed"
      end

    %{
      id: batch.id,
      name: batch.name,
      status: status,
      execution: batch.execution,
      queue: %{
        policy: batch.queue_policy,
        paused_at: batch.paused_at,
        collect_until: batch.collect_until,
        released_at: batch.released_at,
        dispatch_now_at: batch.dispatch_now_at
      },
      expires_at: batch.expires_at,
      counts: counts,
      requests: Enum.map(items, &item_json(&1, results?))
    }
  end

  defp item_json(item, results?) do
    result =
      if results? and item.result do
        case Cipher.open(item.result, item.id <> ":result") do
          {:ok, result} -> result
          _ -> %{error: "result_unavailable"}
        end
      end

    %{
      custom_id: item.custom_id,
      state: item.state,
      error: item.error,
      result: result,
      scheduled_at: item.scheduled_at,
      schedule: item.schedule
    }
  end
end
