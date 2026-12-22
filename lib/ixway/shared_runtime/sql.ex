defmodule Ixway.SharedRuntime.SQL do
  @moduledoc """
  Ecto transaction boundary for the shared-storage slices. Read policy is
  applied on the borrowed backend before binding tenant authority.

  The selected pool must authenticate as the assigned database login. The
  database binder checks the opaque capability and exact context and installs
  authority locally to the transaction. Bindings are never passed to a caller
  callback. Only trusted internal SQL or a closed query planner belongs inside
  the callback. Return the checkout before provider calls, SSE or worker waits.

  Open a new, short transaction. Refuse nested or pre-existing checkouts even
  if the caller believes they already hold compatible authority.
  """

  alias Ixway.Query.TransactionPolicy
  alias Ixway.SharedRuntime.Context

  @key {__MODULE__, :active}

  @type access :: :read | :write

  @doc "Runs a read or write callback in the transaction scope established for the supplied context."
  @spec transact(
          adapter :: module(),
          context :: Context.t(),
          repo :: module(),
          access :: access(),
          fun :: (-> {:ok, value} | {:error, term()})
        ) :: {:ok, value} | {:error, term()}
        when value: var
  def transact(adapter, context, repo, access, fun)
      when access in [:read, :write] and is_function(fun, 0) do
    case Context.within(adapter, context, fn ->
           scoped_transaction(adapter, context, repo, access, fun)
         end) do
      {:ok, result} -> result
      {:error, _reason} = error -> error
    end
  end

  defp scoped_transaction(adapter, context, repo, access, fun) do
    with :ok <- fresh_checkout(repo),
         {:ok, credential} <- credential(adapter, context, access) do
      Process.put(@key, true)

      try do
        repo.transact(fn ->
          with :ok <- transaction_policy(repo, access),
               :ok <- bind(repo, context, credential),
               :ok <- Context.validate(adapter, context) do
            fun.()
          end
        end)
      after
        Process.delete(@key)
      end
    end
  end

  defp fresh_checkout(repo) do
    if Process.get(@key, false) or repo.checked_out?() or repo.in_transaction?(),
      do: {:error, :checkout_already_bound},
      else: :ok
  end

  defp credential(adapter, context, access) do
    with true <- function_exported?(adapter, :sql_credential, 2),
         {:ok, credential} when is_binary(credential) and byte_size(credential) == 64 <-
           adapter.sql_credential(context, access) do
      {:ok, credential}
    else
      _ -> {:error, :sql_scope_refused}
    end
  end

  defp transaction_policy(repo, :read) do
    case TransactionPolicy.apply(repo, 2_000) do
      :ok -> :ok
      {:error, _} -> {:error, :sql_scope_refused}
    end
  end

  defp transaction_policy(repo, :write) do
    case repo.query("SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ WRITE") do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :sql_scope_refused}
    end
  end

  defp bind(repo, context, credential) do
    params = [
      credential,
      context.cell_id,
      context.boot_id,
      context.assignment_id,
      context.tenant_id,
      context.storage_era,
      context.authority_epoch,
      context.placement_generation,
      Atom.to_string(context.purpose),
      context.expires_at
    ]

    result =
      repo.query(
        """
        SELECT CASE WHEN current_user = session_user THEN ixway_scope.bind(
          $1, $2::text::uuid, $3::text::uuid, $4::text::uuid, $5::text::uuid,
          $6, $7, $8, $9, $10
        ) ELSE false END
        """,
        params,
        prepare: :unnamed,
        log: false,
        telemetry_event: nil
      )

    case result do
      {:ok, %{rows: [[true]]}} -> :ok
      _ -> {:error, :sql_scope_refused}
    end
  end
end
