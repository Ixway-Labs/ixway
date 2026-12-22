defmodule Ixway.Gateway.KeyCache do
  @moduledoc """
  Owns the gateway key tables and finite authorization leases.

  Database snapshots run in a monitored, coalesced task. An authority-changing
  event invalidates affected entries immediately and fences any older in-flight
  snapshot. A complete snapshot is built in a new ETS table and installed by one
  pointer write. Lease time starts before the database query, never at completion.
  Peer events trigger refresh; receiving an event never grants fresh authority.
  """
  use GenServer
  alias Ixway.Gateway.{Budget, ClusterDeltas, Key, Keys, RateLimit}

  @typedoc "Authority epoch and read sequence captured before a projection starts."
  @type ticket :: {non_neg_integer(), pos_integer()}

  @typedoc "A superseded read can be retried with fresh authority."
  @type projection_result :: :ok | {:error, :stale_projection | :authority_unavailable}

  @authority :ixway_gateway_key_authority
  @sweep_interval 15_000
  @lease_ms 60_000
  @spend_topic "ixway:gateway:spend"

  @doc "Returns the authority lease length in milliseconds, measured from the start of the read."
  @spec lease_ms() :: pos_integer()
  def lease_ms, do: @lease_ms

  @doc "Starts the local owner of key authority, spend counters and peer updates."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reserves an epoch and sequence number before reading durable authority."
  @spec snapshot_ticket() :: ticket()
  def snapshot_ticket, do: GenServer.call(__MODULE__, :snapshot_ticket)

  @doc "Installs a fresh, ordered snapshot or schedules a refresh if its epoch changed."
  @spec install_snapshot(
          ticket :: ticket(),
          rows :: [{Key.t(), boolean()}],
          started_ms :: integer()
        ) :: :ok | {:error, :authority_unavailable}
  def install_snapshot(ticket, rows, started),
    do: GenServer.call(__MODULE__, {:snapshot, ticket, rows, started}, 15_000)

  @doc false
  @spec put_projection(key :: Key.t(), allowed :: boolean(), started_ms :: integer()) ::
          projection_result()
  def put_projection(key, allowed, started),
    do: put_projection(snapshot_ticket(), key, allowed, started)

  @doc "Publishes one key unless a newer installation or invalidation superseded its read."
  @spec put_projection(
          ticket :: ticket(),
          key :: Key.t(),
          allowed :: boolean(),
          started_ms :: integer()
        ) :: projection_result()
  def put_projection(ticket, key, allowed, started),
    do: GenServer.call(__MODULE__, {:put_projection, ticket, key, allowed, started})

  @doc "Trusted benchmark seam for unsaved node-local credentials. It never copies a peer lease."
  @spec put_ephemeral(key :: Key.t()) :: :ok
  def put_ephemeral(key), do: GenServer.call(__MODULE__, {:put_ephemeral, key})

  @doc "Removes the key locally and fences older reads that could reinstate it."
  @spec invalidate_key(id :: String.t()) :: :ok
  def invalidate_key(id), do: GenServer.call(__MODULE__, {:invalidate_key, id})

  @doc "Invalidates the project's keys immediately and requests a new authority snapshot."
  @spec project_changed(id :: String.t()) :: :ok
  def project_changed(id), do: GenServer.call(__MODULE__, {:project_changed, id})
  @doc false
  @spec await_idle() :: :ok
  def await_idle, do: GenServer.call(__MODULE__, :await_idle, 30_000)

  @doc "Requests an asynchronous refresh without extending any current lease."
  @spec reconcile() :: :ok
  def reconcile do
    send(__MODULE__, :refresh_authority)
    :ok
  end

  @doc "Request-path read; no process call, database query or lease renewal."
  @spec authenticate_hash(hash :: binary()) :: {:ok, Key.t()} | :error | {:error, atom()}
  def authenticate_hash(hash) do
    with :ok <- Ixway.ManagedAuthority.inference_ready() do
      [{:snapshot, table, _fresh_until}] = :ets.lookup(@authority, :snapshot)
      authenticate_in(table, hash)
    end
  rescue
    ArgumentError -> {:error, :authority_unavailable}
    MatchError -> {:error, :authority_unavailable}
  end

  @doc "Finite authority lookup for connection ownership; never trusts attribution."
  @spec authenticate_id(id :: String.t() | nil) :: {:ok, Key.t()} | :error | {:error, atom()}
  def authenticate_id(id) do
    with :ok <- Ixway.ManagedAuthority.inference_ready() do
      [{:snapshot, table, _fresh_until}] = :ets.lookup(@authority, :snapshot)

      case :ets.lookup(table, {:id, id}) do
        [{{:id, ^id}, hash}] -> authenticate_in(table, hash)
        _ -> :error
      end
    end
  rescue
    ArgumentError -> {:error, :authority_unavailable}
    MatchError -> {:error, :authority_unavailable}
  end

  @doc "Checks the locally indexed role key under the same lease as token authentication."
  @spec authenticate_role(role :: String.t()) :: {:ok, Key.t()} | :error | {:error, atom()}
  def authenticate_role(role) do
    with :ok <- Ixway.ManagedAuthority.inference_ready() do
      [{:snapshot, table, _fresh_until}] = :ets.lookup(@authority, :snapshot)

      case :ets.lookup(table, {:role, role}) do
        [{{:role, ^role}, hash}] -> authenticate_in(table, hash)
        _ -> :error
      end
    end
  rescue
    ArgumentError -> {:error, :authority_unavailable}
    MatchError -> {:error, :authority_unavailable}
  end

  defp authenticate_in(table, hash) do
    case :ets.lookup(table, {:token, hash}) do
      [{{:token, ^hash}, %Key{status: status} = key, true, expires}]
      when status in ["active", "qualified"] ->
        cond do
          key.authority_valid_until &&
              not DateTime.after?(key.authority_valid_until, DateTime.utc_now()) ->
            :error

          System.monotonic_time(:millisecond) < expires ->
            Ixway.ManagedAuthority.authorize_key(key)

          true ->
            {:error, :authority_unavailable}
        end

      _ ->
        :error
    end
  end

  @doc "Checks the lease of the last complete snapshot, independently of any single key."
  @spec fresh?() :: boolean()
  def fresh? do
    case :ets.lookup(@authority, :snapshot) do
      [{:snapshot, _table, expires}] -> System.monotonic_time(:millisecond) < expires
      _ -> false
    end
  rescue
    ArgumentError -> false
  end

  @impl true
  def init(opts) do
    :ets.new(Keys.table(), [:named_table, :set, :public, read_concurrency: true])
    :ets.new(Keys.role_table(), [:named_table, :set, :public, read_concurrency: true])

    :ets.new(Budget.table(), [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@authority, [:named_table, :set, :protected, read_concurrency: true])
    ClusterDeltas.create_table()
    warm? = Application.get_env(:ixway, :warm_caches, true)

    state = %{
      epoch: 0,
      sequence: 0,
      installed_sequence: 0,
      sweep_ref: nil,
      sweep_timer: nil,
      refresh_pending: false,
      ephemeral: %{},
      idle_waiters: [],
      sweep_enabled: Keyword.get(opts, :sweep, warm?)
    }

    state =
      if warm? do
        {rows, started} = Keys.load_projection()
        keys = Enum.map(rows, &elem(&1, 0))
        Budget.warm(keys)
        RateLimit.warm(keys)
        install(rows, started, state)
      else
        install([], System.monotonic_time(:millisecond), state)
      end

    Phoenix.PubSub.subscribe(Ixway.PubSub, Keys.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:access")
    Phoenix.PubSub.subscribe(Ixway.PubSub, "ixway:projects")
    Phoenix.PubSub.subscribe(Ixway.PubSub, @spend_topic)
    Phoenix.PubSub.subscribe(Ixway.PubSub, RateLimit.topic())
    Phoenix.PubSub.subscribe(Ixway.PubSub, ClusterDeltas.topic())
    state = if Keyword.get(opts, :sweep, warm?), do: schedule_sweep(state), else: state
    schedule_flush()
    {:ok, state}
  end

  @impl true
  def handle_call(:snapshot_ticket, _from, state) do
    sequence = state.sequence + 1
    {:reply, {state.epoch, sequence}, %{state | sequence: sequence}}
  end

  def handle_call(:await_idle, _from, %{sweep_ref: nil, refresh_pending: false} = state),
    do: {:reply, :ok, state}

  def handle_call(:await_idle, from, state),
    do: {:noreply, %{state | idle_waiters: [from | state.idle_waiters]}}

  def handle_call({:snapshot, {epoch, sequence}, rows, started}, _from, %{epoch: epoch} = state) do
    if sequence > state.installed_sequence and fresh_start?(started) do
      {:reply, :ok, install(rows, started, %{state | installed_sequence: sequence})}
    else
      {:reply, {:error, :authority_unavailable}, state}
    end
  end

  def handle_call({:snapshot, _epoch, _rows, _started}, _from, state) do
    {:reply, :ok, schedule_refresh(state)}
  end

  def handle_call(
        {:put_projection, {epoch, sequence}, key, allowed, started},
        _from,
        %{epoch: epoch} = state
      ) do
    cond do
      sequence <= state.installed_sequence ->
        {:reply, {:error, :stale_projection}, state}

      started <= System.monotonic_time(:millisecond) ->
        put_now(key, allowed, started)

        {:reply, :ok, %{state | epoch: state.epoch + 1, installed_sequence: sequence}}

      true ->
        {:reply, {:error, :authority_unavailable}, state}
    end
  end

  def handle_call({:put_projection, _ticket, _key, _allowed, _started}, _from, state) do
    {:reply, {:error, :stale_projection}, schedule_refresh(state)}
  end

  def handle_call({:invalidate_key, id}, _from, state) do
    invalidate_matching(&(&1.id == id))
    {:reply, :ok, %{state | epoch: state.epoch + 1, ephemeral: Map.delete(state.ephemeral, id)}}
  end

  def handle_call({:put_ephemeral, key}, _from, state) do
    started = System.monotonic_time(:millisecond)
    put_now(key, true, started)
    {:reply, :ok, %{state | ephemeral: Map.put(state.ephemeral, key.id, {key, started})}}
  end

  def handle_call({:project_changed, id}, _from, state) do
    invalidate_matching(&(&1.project_id == id))
    {:reply, :ok, schedule_refresh(%{state | epoch: state.epoch + 1})}
  end

  @impl true
  def handle_info({Keys, origin, message}, state) do
    if origin == node() do
      {:noreply, state}
    else
      invalidate_message(message)
      {:noreply, schedule_refresh(%{state | epoch: state.epoch + 1})}
    end
  end

  def handle_info({:access_changed, user_id, _version}, state) do
    invalidate_matching(
      &(user_id == :all or &1.owner_user_id == user_id or &1.service_custodian_user_id == user_id)
    )

    {:noreply, schedule_refresh(%{state | epoch: state.epoch + 1})}
  end

  def handle_info({:project_changed, project_id}, state) do
    invalidate_matching(&(&1.project_id == project_id))
    {:noreply, schedule_refresh(%{state | epoch: state.epoch + 1})}
  end

  def handle_info(message, state) when message in [:sweep, :refresh_authority] do
    state =
      if Map.has_key?(state, :epoch),
        do: state,
        else:
          Map.merge(state, %{epoch: 0, sequence: 0, installed_sequence: 0, refresh_pending: false})

    if state.sweep_ref do
      {:noreply, %{state | refresh_pending: true}}
    else
      parent = self()
      epoch = state.epoch
      sequence = state.sequence + 1

      {:ok, pid} =
        Task.start(fn ->
          {rows, started} = Keys.load_projection()
          send(parent, {:projection_ready, {epoch, sequence}, rows, started})
          keys = Enum.map(rows, &elem(&1, 0))
          Budget.warm(keys)
          RateLimit.warm(keys)
        end)

      {:noreply,
       %{
         state
         | sequence: sequence,
           sweep_ref: Process.monitor(pid),
           sweep_timer: nil,
           refresh_pending: false
       }}
    end
  end

  def handle_info({:projection_ready, {epoch, sequence}, rows, started}, state) do
    state =
      if epoch == state.epoch and sequence > state.installed_sequence and fresh_start?(started),
        do: install(rows, started, %{state | installed_sequence: sequence}),
        else: %{state | refresh_pending: true}

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{sweep_ref: ref} = state) do
    state = Map.put(state, :sweep_ref, nil)

    if Map.get(state, :refresh_pending, false) do
      send(self(), :refresh_authority)
    else
      for from <- Map.get(state, :idle_waiters, []), do: GenServer.reply(from, :ok)
    end

    state =
      if Map.get(state, :refresh_pending, false),
        do: state,
        else: Map.put(state, :idle_waiters, [])

    {:noreply, schedule_sweep(state)}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({:retire_snapshot, table}, state) do
    :ets.delete(table)
    {:noreply, state}
  end

  def handle_info({:spend_delta, origin, key_id, window, micro_usd}, state) do
    if origin != node(), do: Budget.record_spend(key_id, window, micro_usd)
    {:noreply, state}
  end

  def handle_info({ClusterDeltas, origin, {:deltas, deltas}}, state) do
    if origin != node(), do: ClusterDeltas.apply_remote(deltas)
    {:noreply, state}
  end

  def handle_info(:flush_cluster_deltas, state) do
    ClusterDeltas.flush()
    schedule_flush()
    {:noreply, state}
  end

  def handle_info({RateLimit, origin, {:rpm_delta, key_id, window, count}}, state) do
    if origin != node(), do: RateLimit.apply_delta(:rpm, key_id, window, count)
    {:noreply, state}
  end

  def handle_info({RateLimit, origin, {:tpm_delta, key_id, window, tokens}}, state) do
    if origin != node(), do: RateLimit.apply_delta(:tpm, key_id, window, tokens)
    {:noreply, state}
  end

  defp schedule_refresh(state) do
    send(self(), :refresh_authority)
    # An idle waiter may already be ahead of this self-message in the mailbox.
    # Track queued work before returning so it cannot release a test's shared
    # database owner while the authorization task has yet to start.
    %{state | refresh_pending: true}
  end

  defp install(rows, started, state) do
    table = :ets.new(:ixway_key_snapshot, [:set, :protected, read_concurrency: true])
    expires = started + @lease_ms
    ephemeral = Map.get(state, :ephemeral, %{})
    write_snapshot(table, rows, started, ephemeral)
    rows = rows ++ Enum.map(ephemeral, fn {_id, {key, _}} -> {key, true} end)
    Enum.each(rows, fn {key, allowed} -> put_role(table, key, allowed) end)
    previous = previous_snapshot()
    # Compatibility mirrors are also used for operator tooling. Authentication
    # authority always comes from the atomically selected snapshot.
    Enum.each(rows, &install_mirror/1)
    :ets.insert(@authority, {:snapshot, table, expires})
    prune_mirrors(rows)
    if previous, do: Process.send_after(self(), {:retire_snapshot, previous}, @lease_ms)
    state
  end

  defp write_snapshot(table, rows, started, ephemeral) do
    Enum.each(rows, fn {key, allowed} -> put_token(table, key, allowed, started) end)

    for {_id, {key, lease_start}} <- ephemeral,
        do: put_token(table, key, true, lease_start)
  end

  defp put_token(table, key, allowed, started) do
    :ets.insert(table, [
      {{:token, key.key_hash}, key, allowed, expiry(key, started)},
      {{:id, key.id}, key.key_hash}
    ])
  end

  defp put_role(table, %{status: status, role: role} = key, true)
       when status in ["active", "qualified"] and not is_nil(role),
       do: :ets.insert(table, {{:role, role}, key.key_hash})

  defp put_role(_table, _key, _allowed), do: :ok

  defp previous_snapshot do
    case :ets.lookup(@authority, :snapshot) do
      [{:snapshot, old, _}] -> old
      _ -> nil
    end
  end

  defp install_mirror({%{status: status} = key, _allowed}) when status in ["active", "qualified"],
    do: put_mirror(key, true)

  defp install_mirror(_row), do: :ok

  defp prune_mirrors(rows) do
    fresh =
      MapSet.new(for {key, _} <- rows, key.status in ["active", "qualified"], do: key.key_hash)

    for {hash, _key} <- :ets.tab2list(Keys.table()),
        not MapSet.member?(fresh, hash),
        do: :ets.delete(Keys.table(), hash)

    roles =
      MapSet.new(
        for {key, allowed} <- rows,
            key.status in ["active", "qualified"] and allowed and key.role != nil,
            do: key.role
      )

    for {role, _id, _key} <- :ets.tab2list(Keys.role_table()),
        not MapSet.member?(roles, role),
        do: :ets.delete(Keys.role_table(), role)
  end

  defp put_now(key, allowed, started) do
    [{:snapshot, table, _}] = :ets.lookup(@authority, :snapshot)

    old =
      case :ets.lookup(table, {:token, key.key_hash}) do
        [{_, existing, _, _}] -> existing
        _ -> nil
      end

    unless newer_version?(old, key) do
      put_token(table, key, allowed, started)
      :ets.match_delete(table, {{:role, :_}, key.key_hash})
      put_role(table, key, allowed)
      :ets.match_delete(Keys.role_table(), {:_, key.id, :_})
      put_mirror(key, allowed)
    end

    :ok
  end

  defp newer_version?(nil, _key), do: false
  defp newer_version?(old, key), do: old.credential_version > key.credential_version

  defp put_mirror(%{status: status} = key, allowed) when status in ["active", "qualified"] do
    :ets.insert(Keys.table(), {key.key_hash, key})
    put_role_mirror(key, allowed)
  end

  defp put_mirror(key, _allowed), do: :ets.delete(Keys.table(), key.key_hash)

  defp put_role_mirror(%{role: role} = key, true) when not is_nil(role),
    do: :ets.insert(Keys.role_table(), {role, key.id, key})

  defp put_role_mirror(_key, _allowed), do: :ok

  defp invalidate_matching(predicate) do
    [{:snapshot, table, _}] = :ets.lookup(@authority, :snapshot)

    for {{:token, hash}, key, _allowed, expires} <- :ets.tab2list(table), predicate.(key) do
      :ets.insert(table, {{:token, hash}, key, false, expires})
      :ets.match_delete(table, {{:role, :_}, hash})
      :ets.delete(Keys.table(), hash)
      :ets.match_delete(Keys.role_table(), {:_, key.id, :_})
    end

    :ok
  end

  defp invalidate_message({:key_updated, id}), do: invalidate_matching(&(&1.id == id))
  defp invalidate_message({:key_updated, id, _version}), do: invalidate_matching(&(&1.id == id))
  defp invalidate_message({:key_revoked, id, _hash}), do: invalidate_matching(&(&1.id == id))

  defp invalidate_message({:key_revoked, id, _hash, _version}),
    do: invalidate_matching(&(&1.id == id))

  defp expiry(%{authority_valid_until: nil}, started), do: started + @lease_ms

  defp expiry(%{authority_valid_until: deadline}, started) do
    remaining = DateTime.diff(deadline, DateTime.utc_now(), :millisecond)
    min(started + @lease_ms, System.monotonic_time(:millisecond) + remaining)
  end

  defp fresh_start?(started) do
    age = System.monotonic_time(:millisecond) - started
    age >= 0 and age < @lease_ms
  end

  defp schedule_flush,
    do: Process.send_after(self(), :flush_cluster_deltas, ClusterDeltas.interval_ms())

  defp schedule_sweep(state) do
    if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)

    if Map.get(state, :sweep_enabled, true),
      do: %{
        state
        | sweep_timer: Process.send_after(self(), :sweep, @sweep_interval + :rand.uniform(1_000))
      },
      else: %{state | sweep_timer: nil}
  end
end
