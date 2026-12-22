defmodule Ixway.SharedRuntime.InferenceWorker do
  @moduledoc """
  Performs short durable claim and settlement operations outside the public
  connection process. An uncertain claim always retains its original UUID.
  """
  alias Ixway.SharedRuntime.{
    Context,
    InferencePolicy,
    InferenceService,
    InferenceSlots,
    SettlementStore,
    SQL,
    WorkClaims
  }

  alias Ixway.SharedRuntime.InferenceService.Writer

  @doc "Reserves dispatch against the admitted route and the request’s input and output bounds."
  @typedoc "The admitted request and prepared settlement retained together until the append is confirmed."
  @type work ::
          {module(), Context.t(), Ixway.SharedRuntime.KeyAuthority.inference_admission(),
           Ecto.UUID.t(), Ixway.Observe.Settlement.t()}

  @spec claim(module(), Context.t(), map(), Ecto.UUID.t(), map(), pos_integer(), pos_integer()) ::
          :ok | {:error, atom()}
  def claim(adapter, ingress, admission, id, route, bytes, output) do
    params = [
      route.id,
      id,
      admission.project_id,
      admission.key_id,
      admission.credential_version,
      bytes,
      output,
      admission.custody.generation
    ]

    case worker(fn -> claim_worker(adapter, ingress, admission, id, params) end) do
      {:ok, :claimed} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc """
  Load the original admissions and tariffs for unresolved enrolled requests in
  this tenant and storage era. A trusted reconciler can pair a retained outcome
  with this admission for SettlementStore.append/5. Missing provider evidence
  keeps the original claim. This read never redispatches.
  """
  @spec pending(module(), Context.t(), module(), Ecto.UUID.t() | nil) ::
          {:ok, [map()]} | {:error, atom()}
  def pending(adapter, %Context{purpose: :inference_reconcile} = ctx, repo, after_id) do
    with true <- is_nil(after_id) or Ecto.UUID.cast(after_id) == {:ok, after_id},
         {:ok, rows} <-
           SQL.transact(adapter, ctx, repo, :read, fn -> unresolved(repo, after_id) end),
         :ok <- Context.validate(adapter, ctx) do
      {:ok, Enum.map(rows, &original/1)}
    else
      _ -> {:error, :custody_unavailable}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :custody_unavailable}
  end

  def pending(_, _, _, _), do: {:error, :custody_unavailable}

  defp unresolved(repo, after_id) do
    with {:ok, %{rows: rows}} <-
           repo.query("SELECT * FROM ixway_scope.unsettled_inference($1::text::uuid)", [after_id],
             log: false
           ),
         do: {:ok, rows}
  end

  defp original([
         id,
         cell,
         boot,
         assignment,
         tenant,
         era,
         epoch,
         placement,
         project,
         key,
         version,
         lineage,
         kind,
         subject,
         app,
         mode,
         generation,
         route,
         model,
         backend,
         input,
         output,
         at
       ]) do
    %{
      id: id,
      accepted_at: at,
      admission: %{
        scope: {cell, boot, assignment, tenant, era, epoch, placement},
        project_id: project,
        key_id: key,
        credential_version: version,
        database_lineage: lineage,
        custody: %{kind: kind, subject: subject, app: app, mode: mode, generation: generation}
      },
      route: %{id: route, model: model, backend: backend, input_rate: input, output_rate: output}
    }
  end

  defp claim_worker(adapter, ingress, admission, id, params) do
    with {:ok, ctx} <- delegated(adapter, ingress, admission, id, :request_dispatch) do
      SQL.transact(adapter, ctx, Writer, :write, fn ->
        reserve(ctx, params, admission.database_lineage)
      end)
    end
  end

  defp reserve(ctx, params, lineage) do
    with :ok <- InferencePolicy.storage(Writer, lineage),
         :ok <- WorkClaims.lock(Writer, ctx),
         {:ok, %{rows: [[true]]}} <-
           Writer.query(
             "SELECT ixway_scope.admit_inference($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5,$6,$7,$8)",
             params,
             log: false
           ) do
      {:ok, :claimed}
    else
      {:ok, %{rows: [[false]]}} -> {:error, :dispatch_not_granted}
      _ -> {:error, :custody_unavailable}
    end
  end

  @doc "Attempts a durable append and requests transfer of the tenant slot for retry on failure."
  @spec settle(slot :: reference(), work :: work()) ::
          {:ok, SettlementStore.confirmation()} | {:error, atom()}
  def settle(slot, work) do
    case worker(fn -> append(work) end) do
      {:ok, _} = confirmed ->
        confirmed

      {:error, _} = error ->
        InferenceSlots.retain(slot, work)
        error
    end
  end

  @doc false
  @spec retry(work :: work(), delay :: non_neg_integer()) :: :ok
  def retry(work, delay \\ 250) do
    Process.sleep(delay)

    case append(work) do
      {:ok, _} -> :ok
      {:error, _} -> retry(work, min(delay * 2, 30_000))
    end
  end

  defp append({adapter, ingress, admission, id, settlement}) do
    with {:ok, ctx} <- delegated(adapter, ingress, admission, id, :request_settle) do
      SettlementStore.append(adapter, ctx, Writer, admission, settlement)
    end
  end

  defp delegated(adapter, original, admission, id, purpose) do
    with {:ok, ctx} <-
           Context.resolve(adapter, {:accepted_request, original, admission, id}, purpose),
         true <- Context.scope_key(ctx) == admission.scope do
      {:ok, ctx}
    else
      _ -> {:error, :custody_unavailable}
    end
  end

  defp worker(fun) do
    task = Task.Supervisor.async_nolink(InferenceService.Workers, fun)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :custody_unavailable}
    end
  rescue
    # The supervisor can still be reclaiming the last worker after its owner exited.
    RuntimeError -> {:error, :custody_unavailable}
  catch
    :exit, _ -> {:error, :custody_unavailable}
  end
end
