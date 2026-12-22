defmodule Ixway.Pricing.TenantTable do
  @moduledoc """
  Local pricing projections for a trusted shared-runtime composition.

  Start one owner with the adapter, cell ID, physical boot ID, restricted read
  repo and capacity limits. Refresh off the request path using a delegated
  `:pricing_snapshot` context. The ordinary price resolver can then read rates
  from a current `:pricing_read` or `:gateway_inference` scope. It never checks
  out SQL and a missing or expired projection returns an unpriced result.
  """
  use GenServer
  import Ecto.Query

  alias Ixway.Pricing.PriceRow
  alias Ixway.SharedRuntime.{Context, SQL}

  @doc "Starts the owner of assignment-scoped price snapshots."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Rebuilds the price snapshot for a validated pricing assignment."
  @spec refresh(Context.t()) :: :ok | {:error, atom()}
  def refresh(%Context{purpose: :pricing_snapshot} = context) do
    if Context.bound?() and Context.current() != {:ok, context},
      do: {:error, :unauthenticated},
      else: GenServer.call(__MODULE__, {:refresh, context}, :infinity)
  end

  def refresh(_), do: {:error, :unauthenticated}

  @doc false
  @spec fetch_rows(model :: String.t() | nil, usage_type :: String.t()) ::
          {:ok, [map()]} | {:error, :pricing_unavailable}
  def fetch_rows(model, usage_type) do
    with [{:adapter, adapter}] <- :ets.lookup(__MODULE__, :adapter),
         {:ok, %{purpose: purpose} = context} when purpose in [:pricing_read, :gateway_inference] <-
           Context.current(adapter),
         key = Context.scope_key(context),
         [{^key, expires, deadline, table}] <- :ets.lookup(__MODULE__, key),
         true <- fresh?(expires, deadline) do
      exact = lookup(table, {:exact, model, usage_type})

      wild =
        for {prefix, row} <- lookup(table, {:wild, usage_type}),
            is_binary(model) and String.starts_with?(model, prefix),
            do: row

      if fresh?(expires, deadline) and Context.current(adapter) == {:ok, context},
        do: {:ok, exact ++ wild},
        else: {:error, :pricing_unavailable}
    else
      _ -> {:error, :pricing_unavailable}
    end
  rescue
    # The owner can stop or replace a table between the directory and row reads.
    ArgumentError -> {:error, :pricing_unavailable}
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> value
      [] -> []
    end
  end

  @impl true
  def init(opts) do
    cell = Keyword.fetch!(opts, :cell_id)
    boot = Keyword.fetch!(opts, :boot_id)
    adapter = Keyword.fetch!(opts, :adapter)
    max = Keyword.fetch!(opts, :max_assignments)
    limit = Keyword.fetch!(opts, :max_rows)
    repo = Keyword.fetch!(opts, :repo)

    with {:ok, ^cell} <- Ecto.UUID.cast(cell),
         {:ok, ^boot} <- Ecto.UUID.cast(boot),
         true <- is_integer(max) and max in 1..1024 and is_integer(limit) and limit in 1..10_000 do
      if pool = opts[:dynamic_repo], do: repo.put_dynamic_repo(pool)
      :ets.new(__MODULE__, [:set, :named_table, :protected, read_concurrency: true])
      :ets.insert(__MODULE__, {:adapter, adapter})
      {:ok, %{cell: cell, boot: boot, adapter: adapter, repo: repo, max: max, limit: limit}}
    else
      _ -> {:stop, :invalid_pricing_projection}
    end
  end

  @impl true
  def handle_call({:refresh, context}, _from, state) do
    reply =
      with :ok <- Context.validate(state.adapter, context),
           true <- context.cell_id == state.cell and context.boot_id == state.boot do
        replace(state, context)
      else
        _ -> {:error, :unauthenticated}
      end

    {:reply, reply, state}
  end

  defp replace(state, context) do
    key = Context.scope_key(context)
    prune()

    if :ets.member(__MODULE__, key) or :ets.info(__MODULE__, :size) - 1 < state.max,
      do: load_current(state, context, key),
      else: {:error, :pricing_capacity}
  end

  defp load_current(state, context, key) do
    expires = context.expires_at

    deadline =
      System.monotonic_time(:millisecond) + expires * 1000 - System.system_time(:millisecond)

    with {:ok, rows} <- read_prices(state, context),
         :ok <- Context.validate(state.adapter, context),
         true <- fresh?(expires, deadline) do
      old = :ets.lookup(__MODULE__, key)
      :ets.insert(__MODULE__, {key, expires, deadline, snapshot(rows)})
      Enum.each(old, fn {_, _, _, previous} -> :ets.delete(previous) end)
      :ok
    else
      _ ->
        discard(key)
        {:error, :pricing_unavailable}
    end
  end

  defp read_prices(%{repo: repo, limit: limit, adapter: adapter}, context) do
    SQL.transact(adapter, context, repo, :read, fn ->
      scoped_rows(repo, context.tenant_id, limit)
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :pricing_unavailable}
  end

  defp scoped_rows(repo, tenant_id, limit) do
    posture =
      repo.query(
        "SELECT ixway_scope.current_tenant() = $1::text::uuid AND pg_catalog.row_security_active('public.price_rows')",
        [tenant_id],
        log: false
      )

    case posture do
      {:ok, %{rows: [[true]]}} -> limited_rows(repo, tenant_id, limit)
      _ -> {:error, :pricing_unavailable}
    end
  end

  defp limited_rows(repo, tenant_id, limit) do
    query =
      from r in PriceRow.snapshot_query(),
        where: field(r, "tenant_id") == type(^tenant_id, :binary_id),
        limit: ^(limit + 1)

    rows = repo.all(query, log: false)
    if length(rows) <= limit, do: {:ok, rows}, else: {:error, :pricing_capacity}
  end

  defp snapshot(rows) do
    table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])
    {wild, exact} = Enum.split_with(rows, &String.ends_with?(&1.pattern, "*"))

    for {{model, type}, group} <- Enum.group_by(exact, &{&1.pattern, &1.usage_type}),
        do: :ets.insert(table, {{:exact, model, type}, group})

    for {type, group} <- Enum.group_by(wild, & &1.usage_type),
        do:
          :ets.insert(
            table,
            {{:wild, type}, Enum.map(group, &{String.trim_trailing(&1.pattern, "*"), &1})}
          )

    table
  end

  defp fresh?(expires, deadline),
    do: System.system_time(:second) < expires and System.monotonic_time(:millisecond) < deadline

  defp prune do
    for {key, expires, deadline, _} <- :ets.tab2list(__MODULE__),
        not fresh?(expires, deadline),
        do: discard(key)
  end

  defp discard(key) do
    for {_, _, _, table} <- :ets.take(__MODULE__, key), do: :ets.delete(table)
  end
end
