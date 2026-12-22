defmodule Ixway.Repo do
  @moduledoc "Primary PostgreSQL repository for gateway configuration, accounts and durable observations."

  use Ecto.Repo,
    otp_app: :ixway,
    adapter: Ecto.Adapters.Postgres

  @impl true
  def init(_type, config), do: {:ok, without_jit(config)}

  @doc """
  Turns Postgres JIT compilation off for a connection's session.

  Analytic reads over chunked block sequences (recursive sends, window
  aggregates) carry planner costs far above `jit_above_cost`, so Postgres
  compiled them with inlining and optimization: a 250ms repetition read could
  spend a further second in JIT. Nothing here runs long enough to repay
  compilation. An explicit `jit` parameter in the configuration wins.
  """
  @spec without_jit(config :: keyword()) :: keyword()
  def without_jit(config) do
    Keyword.update(config, :parameters, [jit: "off"], &Keyword.put_new(&1, :jit, "off"))
  end

  @doc """
  Lets the current transaction commit without waiting for its WAL to reach
  disk (ADR-0146). Call it inside `transaction/2`; it lasts until the commit.

  Only for a write that something later in WAL order vouches for. WAL is
  flushed in order, so a synchronous commit written after this one makes
  this one durable too, and a crash before that loses both together:

    * block and capture storage, vouched for by the derive job the writer
      inserts once every storage group has returned — a crash that loses the
      storage loses the job with it, which is the ledger row settling
      without its observation, the failure the writer already reports;
    * a derive job's writes, vouched for by Oban marking the job complete —
      a crash that loses them leaves the job to be run again, and every one
      of them is idempotent.

  The ledger and the rollups never use it: nothing after them re-creates
  them.
  """
  @spec commit_without_flush!() :: :ok
  def commit_without_flush! do
    query!("SET LOCAL synchronous_commit = off")
    :ok
  end
end
