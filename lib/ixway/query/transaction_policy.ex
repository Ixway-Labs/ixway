defmodule Ixway.Query.TransactionPolicy do
  @moduledoc """
  Sets the server policy on the backend assigned to the current read transaction.

  Apply it immediately after checkout, before binding tenant SQL authority or
  executing application queries. All settings end with the transaction so direct
  connections and transaction pools can reuse the backend safely.
  """

  @policy """
  SELECT
    pg_catalog.set_config('statement_timeout', $1, true),
    pg_catalog.set_config('idle_in_transaction_session_timeout', '5000', true),
    pg_catalog.set_config('work_mem', '16MB', true),
    pg_catalog.set_config('jit', 'off', true)
  """

  @doc "Pins the current transaction to read-only queries with bounded time and working memory."
  @spec apply(repo :: module(), statement_timeout_ms :: pos_integer()) ::
          :ok | {:error, Exception.t()}
  def apply(repo, statement_timeout_ms)
      when is_integer(statement_timeout_ms) and statement_timeout_ms > 0 do
    with {:ok, _} <-
           repo.query("SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [], log: false),
         {:ok, _} <- repo.query(@policy, [Integer.to_string(statement_timeout_ms)], log: false) do
      :ok
    end
  end
end
