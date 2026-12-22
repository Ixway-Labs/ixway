defmodule Ixway.SharedRuntime.KeyAuthority do
  @moduledoc """
  Short-lived inference key projections for one composed serving boot.

  A trusted composition refreshes each assignment off-path using a delegated
  `:gateway_key_snapshot` context. Only an independently verified
  `:gateway_key_check` scope can check a token. The projection is a credential
  check for the shared read listener. Inference boots use the separate
  `:inference_snapshot` purpose to project scoped keys, routes and allocations.
  Only `:gateway_inference` can read those routes. The worker reserves against
  the original policy revision before dispatch.
  """

  use GenServer
  alias Ixway.Gateway.Keys
  alias Ixway.SharedRuntime.{Context, InferencePolicy, InferenceSlots, SQL}

  @lease_ms 5_000
  @select """
  WITH scope AS MATERIALIZED (SELECT ixway_scope.current_tenant() AS tenant_id)
  SELECT k.key_hash, k.id::text, p.id::text, k.credential_version,
         extract(epoch FROM k.expires_at)::bigint
  FROM scope
  JOIN public.virtual_keys AS k ON k.tenant_id = scope.tenant_id
  JOIN public.projects AS p ON p.tenant_id = k.tenant_id AND p.id = k.project_id
  WHERE scope.tenant_id = $1::text::uuid
    AND k.status = 'active' AND p.status = 'active'
    AND (k.expires_at IS NULL OR k.expires_at > timezone('UTC', now()))
  LIMIT $2
  """
  @posture """
  SELECT ixway_scope.current_tenant() = $1::text::uuid
    AND pg_catalog.row_security_active('public.virtual_keys')
    AND pg_catalog.row_security_active('public.projects')
  """

  @type admission :: %{
          required(:scope) => Context.scope_key(),
          required(:key_id) => Ecto.UUID.t(),
          required(:project_id) => Ecto.UUID.t(),
          required(:credential_version) => pos_integer(),
          optional(:database_lineage) => String.t(),
          optional(:custody) => map()
        }

  @typedoc "An inference key’s custody and scope, optionally bound to the listener’s storage lineage."
  @type inference_admission :: %{
          required(:scope) => Context.scope_key(),
          required(:key_id) => Ecto.UUID.t(),
          required(:project_id) => Ecto.UUID.t(),
          required(:credential_version) => pos_integer(),
          required(:custody) => map(),
          optional(:database_lineage) => String.t()
        }

  @doc "Starts the boot-local owner of short-lived key projections."
  @spec start_link(options :: keyword()) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)

  @doc "Replace one assignment's projection by reading current PostgreSQL authority."
  @spec refresh(context :: Context.t()) :: :ok | {:error, atom()}
  def refresh(%Context{purpose: purpose} = context)
      when purpose in [:gateway_key_snapshot, :inference_snapshot] do
    if not Context.bound?() or Context.current() == {:ok, context},
      do: GenServer.call(__MODULE__, {:refresh, context}, @lease_ms),
      else: {:error, :unauthenticated}
  catch
    :exit, _ -> {:error, :authority_unavailable}
  end

  def refresh(_context), do: {:error, :unauthenticated}

  @doc "Check a token with only local context validation and ETS reads."
  @spec verify(token :: binary()) :: {:ok, admission()} | {:error, atom()}
  def verify(token) when is_binary(token) and byte_size(token) in 1..1024 do
    projected(Keys.hash_token(token), :gateway_key_check)
  end

  def verify(_token), do: {:error, :unauthenticated}

  @doc "Resolve a hashed gateway key to its native admission and permitted route in the current inference scope."
  @spec inference(binary()) ::
          {:ok, {inference_admission(), InferencePolicy.t()}} | {:error, atom()}
  def inference(<<_::256>> = hash), do: projected(hash, :gateway_inference)

  defp projected(hash, purpose) do
    with [{:adapter, adapter}] <- :ets.lookup(__MODULE__, :adapter),
         {:ok, %Context{purpose: ^purpose} = context} <- Context.current(adapter),
         scope = Context.scope_key(context),
         [{^scope, deadline, expires, table}] <- :ets.lookup(__MODULE__, scope),
         true <- fresh?(deadline, expires),
         {:ok, key} <- lookup(table, hash, scope, purpose),
         {:ok, ^context} <- Context.current(adapter),
         [{^scope, ^deadline, ^expires, ^table}] <- :ets.lookup(__MODULE__, scope),
         true <- fresh?(deadline, expires) do
      {:ok, key}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :authority_unavailable}
    end
  rescue
    ArgumentError -> {:error, :authority_unavailable}
  end

  @impl true
  def init(options) do
    state =
      Map.new(
        Keyword.take(options, [:adapter, :cell_id, :boot_id, :repo, :max_assignments, :max_keys])
      )

    if valid_options?(state) do
      if pool = options[:dynamic_repo], do: state.repo.put_dynamic_repo(pool)
      :ets.new(__MODULE__, [:named_table, :set, :protected, read_concurrency: true])
      :ets.insert(__MODULE__, {:adapter, state.adapter})

      {:ok,
       Map.put(state, :purpose, Keyword.get(options, :snapshot_purpose, :gateway_key_snapshot))}
    else
      {:stop, :invalid_key_authority_options}
    end
  end

  @impl true
  def handle_call({:refresh, context}, _from, state) do
    result =
      with true <- context.purpose == state.purpose,
           :ok <- Context.validate(state.adapter, context),
           true <- context.cell_id == state.cell_id and context.boot_id == state.boot_id do
        refresh_local(state, context)
      else
        _ -> {:error, :unauthenticated}
      end

    {:reply, result, state}
  end

  defp valid_options?(%{
         adapter: adapter,
         cell_id: cell,
         boot_id: boot,
         max_assignments: assignments,
         max_keys: keys
       }) do
    Context.compatible(adapter) == :ok and Ecto.UUID.cast(cell) == {:ok, cell} and
      Ecto.UUID.cast(boot) == {:ok, boot} and assignments in 1..1024 and keys in 1..10_000
  end

  defp valid_options?(_state), do: false

  defp refresh_local(state, context) do
    scope = Context.scope_key(context)
    prune()

    if :ets.member(__MODULE__, scope) or :ets.info(__MODULE__, :size) - 1 < state.max_assignments,
      do: replace(state, context, scope),
      else: {:error, :authority_capacity}
  end

  defp replace(state, context, scope) do
    deadline = System.monotonic_time(:millisecond) + @lease_ms
    expires = context.expires_at

    with {:ok, rows} <- read_rows(state, context),
         :ok <- Context.validate(state.adapter, context),
         true <- fresh?(deadline, expires) do
      table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])

      :ets.insert(table, Enum.map(rows, &List.to_tuple/1))

      old = :ets.lookup(__MODULE__, scope)
      :ets.insert(__MODULE__, {scope, deadline, expires, table})
      Enum.each(old, fn {_, _, _, previous} -> :ets.delete(previous) end)
      :ok
    else
      _ ->
        discard(scope)
        {:error, :authority_unavailable}
    end
  end

  defp read_rows(
         %{purpose: :inference_snapshot, repo: repo, adapter: adapter, max_keys: limit},
         context
       ) do
    SQL.transact(adapter, context, repo, :read, fn ->
      with :ok <- InferencePolicy.storage(repo, InferenceSlots.lineage()),
           do: InferencePolicy.read(repo, limit)
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :authority_unavailable}
  end

  defp read_rows(%{repo: repo, adapter: adapter, max_keys: limit}, context) do
    SQL.transact(adapter, context, repo, :read, fn ->
      with {:ok, %{rows: [[true]]}} <- repo.query(@posture, [context.tenant_id], log: false),
           {:ok, %{rows: rows}} <- repo.query(@select, [context.tenant_id, limit + 1], log: false),
           true <- length(rows) <= limit do
        {:ok, rows}
      else
        _ -> {:error, :authority_unavailable}
      end
    end)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :authority_unavailable}
  end

  defp lookup(table, hash, scope, purpose) do
    now = System.system_time(:second)

    case :ets.lookup(table, hash) do
      [{_, key, project, version, expiry}]
      when purpose == :gateway_key_check and (is_nil(expiry) or expiry > now) ->
        {:ok, %{scope: scope, key_id: key, project_id: project, credential_version: version}}

      [{_, key, project, version, expiry, route}]
      when purpose == :gateway_inference and expiry > now ->
        {:ok,
         {%{
            scope: scope,
            key_id: key,
            project_id: project,
            credential_version: version,
            custody: route.custody
          }, route}}

      _ ->
        {:error, :unauthenticated}
    end
  end

  defp fresh?(deadline, expires),
    do: System.monotonic_time(:millisecond) < deadline and System.system_time(:second) < expires

  defp prune do
    for {scope, deadline, expires, _table} <- :ets.tab2list(__MODULE__),
        not fresh?(deadline, expires),
        do: discard(scope)
  end

  defp discard(scope) do
    for {_, _, _, table} <- :ets.take(__MODULE__, scope), do: :ets.delete(table)
  end
end
