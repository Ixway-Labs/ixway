defmodule Ixway.QueryRepo do
  @moduledoc """
  The second, read-only repo the query surface executes on (ADR-0068).

  `read_only: true` leaves every write function undefined at compile time;
  connection settings come from `init/2`: the
  same database as `Ixway.Repo` (or `QUERY_DATABASE_URL`, for a replica or
  a lesser role), its own small pool (`QUERY_POOL_SIZE`, default 3) tuned to
  shed rather than queue, and Postgres GUCs sent in the startup packet so
  every connection is bounded from its first statement —
  `statement_timeout` (the real cancel; `query.statement_timeout_ms`,
  restart-required because it is a pool parameter),
  `idle_in_transaction_session_timeout`, `default_transaction_read_only`,
  `work_mem` and `jit` off.

  With `QUERY_POOL_MODE=transaction` and a separate `QUERY_DATABASE_URL`,
  `read_transaction/2` sets the same policy on the assigned backend before
  executing a read. Use that entry point for runtime reads. Its callback
  accepts trusted SQL or a validated query plan.

  The primary pool is untouched: a slow analytic read here cannot queue a
  ledger commit or an Oban job there.

  Configuration is derived rather than declared per environment: `init/2`
  reads `Ixway.Repo`'s resolved config for the connection and replaces the
  pool. In test that also means *no sandbox* on this repo — it reads what
  the primary has committed, which is exactly what `Ixway.QueryCase`
  arranges for the tests that execute queries.

  Not a readiness gate: it starts after the primary and the settings cache,
  and a down query pool never blocks proxying (`.reach.exs` forbids every
  request-path module from reaching `Ixway.Query.*`).
  """

  use Ecto.Repo, otp_app: :ixway, adapter: Ecto.Adapters.Postgres, read_only: true

  alias Ixway.Operator.Settings
  alias Ixway.Query.TransactionPolicy

  @inherited ~w(url hostname port username password database socket_dir socket ssl ssl_opts
               socket_options show_sensitive_data_on_connection_error stacktrace log
               migration_lock)a

  @impl true
  def init(_type, config) do
    primary = Application.get_env(:ixway, Ixway.Repo, [])
    query_url = System.get_env("QUERY_DATABASE_URL")
    mode = pool_mode(query_url)

    derived =
      primary
      |> Keyword.take(@inherited)
      |> Keyword.merge(
        pool_size: pool_size(),
        # Shed, do not queue: a fourth concurrent query gets a
        # `DBConnection.ConnectionError` in ~200ms rather than a slow answer
        # behind someone else's scan.
        queue_target: 200,
        queue_interval: 1_000,
        parameters: parameters(mode)
      )
      |> query_connection(query_url)

    {:ok, Keyword.merge(config, derived)}
  end

  defp query_connection(config, nil), do: config

  defp query_connection(config, url) do
    config
    |> Keyword.drop([:hostname, :port, :username, :password, :database])
    |> Keyword.put(:url, url)
  end

  defp pool_mode(url) do
    case System.get_env("QUERY_POOL_MODE", "direct") do
      "direct" ->
        :direct

      "transaction" when is_binary(url) and byte_size(url) > 0 ->
        :transaction

      "transaction" ->
        raise ArgumentError, "transaction query pooling requires QUERY_DATABASE_URL"

      _ ->
        raise ArgumentError, "QUERY_POOL_MODE must be direct or transaction"
    end
  end

  defp parameters(:transaction), do: [application_name: "ixway_query"]

  defp parameters(:direct) do
    [
      application_name: "ixway_query",
      statement_timeout: Integer.to_string(statement_timeout_ms()),
      idle_in_transaction_session_timeout: "5000",
      default_transaction_read_only: "on",
      work_mem: "16MB",
      jit: "off"
    ]
  end

  @doc """
  Run a trusted read in a fresh analytical transaction.

  A per-read timeout may tighten the configured statement budget.
  """
  @spec read_transaction(fun :: (-> result), options :: [statement_timeout_ms: pos_integer()]) ::
          {:ok, result} | {:error, term()}
        when result: var
  def read_transaction(fun, options \\ []) when is_function(fun, 0) do
    if checked_out?(),
      do: {:error, :query_checkout_already_open},
      else: run_read_transaction(fun, options)
  end

  defp run_read_transaction(fun, options) do
    pool_timeout = statement_timeout_ms()
    timeout = min(Keyword.get(options, :statement_timeout_ms, pool_timeout), pool_timeout)
    mode = pool_mode(System.get_env("QUERY_DATABASE_URL"))

    transact(
      fn ->
        with :ok <- apply_read_policy(mode, timeout, pool_timeout), do: {:ok, fun.()}
      end,
      timeout: pool_timeout + 1_000
    )
  end

  defp apply_read_policy(:transaction, timeout, _pool_timeout),
    do: TransactionPolicy.apply(__MODULE__, timeout)

  defp apply_read_policy(:direct, timeout, pool_timeout) when timeout < pool_timeout do
    case query("SELECT pg_catalog.set_config('statement_timeout', $1, true)", [
           Integer.to_string(timeout)
         ]) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp apply_read_policy(:direct, _timeout, _pool_timeout), do: :ok

  @doc "The configured analytical statement budget, in milliseconds."
  @spec statement_timeout_ms() :: pos_integer()
  def statement_timeout_ms do
    case Settings.resolve("query.statement_timeout_ms") do
      {:ok, %{value: ms}} when is_integer(ms) and ms > 0 -> ms
      _other -> 10_000
    end
  end

  defp pool_size do
    case System.get_env("QUERY_POOL_SIZE") do
      nil -> 3
      raw -> String.to_integer(raw)
    end
  end
end
