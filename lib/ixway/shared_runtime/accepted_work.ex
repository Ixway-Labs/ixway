defmodule Ixway.SharedRuntime.AcceptedWork do
  @moduledoc """
  Durable pre-dispatch custody for a trusted, off-path inference worker.

  Supply the original verified key admission, a stable request UUID and a
  delegated dispatch scope for the same assignment. The worker must already
  have authorized the route, model and spend. Only the process receiving the
  first confirmed claim may run the relay. A duplicate or ambiguous commit
  never authorizes another provider attempt, even after a boot change.

  The callback runs outside the checkout under the dispatch binding. It
  returns the latest client connection (or worker result) and a prepared
  metadata settlement. Obtain fresh writer authority after streaming. On a
  pending settlement retain the admission and prepared result for append
  retry. A worker that loses its result leaves an unresolved durable claim.
  """
  alias Ixway.Observe.Settlement
  alias Ixway.SharedRuntime.{Context, KeyAuthority, SettlementStore, WorkClaims}

  @type entry :: %{id: Ecto.UUID.t(), admission: KeyAuthority.admission()}
  @type authority :: {module(), Context.t(), module()}
  @type delegated_writer :: (-> {:ok, Context.t()} | {:error, atom()})
  @type outcome(reply) ::
          {:ok, reply, SettlementStore.confirmation()}
          | {:error, atom()}
          | {:settlement_pending, reply, Settlement.t(), atom()}
          | {:outcome_unknown, reply, :request_id_mismatch}

  @doc """
  Execute one authorized egress attempt from a worker. The selected transport
  retains stream ownership. Its latest connection and outcome are preserved
  when obtaining writer authority or committing settlement fails.
  """
  @spec relay(
          authority :: authority(),
          admission :: KeyAuthority.admission(),
          id :: Ecto.UUID.t(),
          attempt :: {module(), Ixway.Egress.Request.t(), Plug.Conn.t()},
          prepare :: (term(), :ok | :upstream_error | :error -> Settlement.t()),
          writer :: delegated_writer()
        ) ::
          outcome(Plug.Conn.t())
  def relay({adapter, ctx, repo}, admission, id, {transport, request, conn}, prepare, writer) do
    run(
      adapter,
      ctx,
      repo,
      admission,
      id,
      fn ->
        {status, latest, result} = transport.execute(request, conn)
        {latest, prepare.(result, status)}
      end,
      writer
    )
  end

  @doc "List up to 100 unresolved claims and their original admissions for one tenant era after an optional UUID cursor."
  @spec pending(
          adapter :: module(),
          context :: Context.t(),
          repo :: module(),
          after_id :: Ecto.UUID.t() | nil
        ) ::
          {:ok, [entry()]} | {:error, atom()}
  defdelegate pending(adapter, context, repo, after_id), to: WorkClaims

  @doc "Run a preauthorized worker operation after its first confirmed durable claim."
  @spec run(
          adapter :: module(),
          dispatch :: Context.t(),
          repo :: module(),
          admission :: KeyAuthority.admission(),
          id :: Ecto.UUID.t(),
          relay :: (-> {reply, Settlement.t()}),
          writer :: delegated_writer()
        ) :: outcome(reply)
        when reply: var
  def run(
        adapter,
        %Context{purpose: :request_dispatch} = ctx,
        repo,
        %{scope: scope, project_id: _, key_id: _, credential_version: version} = admission,
        id,
        relay,
        writer
      )
      when is_integer(version) and version > 0 do
    with true <- scope == Context.scope_key(ctx) and Ecto.UUID.cast(id) == {:ok, id},
         {:ok, :claimed} <- WorkClaims.claim(adapter, ctx, repo, admission, id),
         {:ok, {reply, %Settlement{} = result}} <- Context.within(adapter, ctx, relay) do
      with ^id <- result.envelope.request_ids.ours,
           {:ok, current} <- writer.(),
           {:ok, confirmed} <- SettlementStore.append(adapter, current, repo, admission, result) do
        {:ok, reply, confirmed}
      else
        {:error, reason} -> {:settlement_pending, reply, result, reason}
        _ -> {:outcome_unknown, reply, :request_id_mismatch}
      end
    else
      false -> {:error, :invalid_admission}
      {:error, _} = refusal -> refusal
    end
  end

  def run(_, _, _, _, _, _, _), do: {:error, :invalid_admission}
end
