defmodule Ixway.ManagedAuthority do
  @moduledoc """
  Node-local external eligibility. Standalone deployments do not depend on it.

  A managed node starts closed and requires its own single-use challenge before
  every renewal. The original challenge and external expiry cap every read;
  reading a database row, refreshing KeyCache or restarting cannot renew either.
  No database query or process call occurs on credential admission.
  """
  use GenServer
  alias Ixway.Gateway.KeyCache
  alias Ixway.Installation
  alias Ixway.ManagedAuthority.Requests
  @table __MODULE__
  @lease_ms 55_000
  @clock_allowance_ms 5_000

  @doc "Starts the node’s authority process with no active managed lease."
  @spec start_link(opts :: keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Reports whether this installation requires external authority."
  @spec managed?() :: boolean()
  def managed?, do: Installation.configured()[:mode] == :managed

  @doc "Returns the maximum lifetime in milliseconds of a renewal challenge."
  @spec lease_ms() :: pos_integer()
  def lease_ms, do: @lease_ms

  @doc "Creates a bounded challenge on this boot; a management credential is required upstream."
  @spec challenge() ::
          {:ok, %{String.t() => String.t() | pos_integer()}} | {:error, :renewal_capacity}
  def challenge, do: GenServer.call(__MODULE__, :challenge)

  @doc false
  @spec prepare(operation :: String.t(), challenge :: String.t(), snapshot :: map()) ::
          :ok | {:error, :fresh_challenge_required}
  def prepare(operation, challenge, snapshot),
    do: GenServer.call(__MODULE__, {:prepare, operation, challenge, snapshot})

  @doc false
  @spec activate(operation :: String.t()) :: :ok | {:error, :fresh_challenge_required}
  def activate(operation), do: GenServer.call(__MODULE__, {:activate, operation})

  @doc "A permanent directory denial wins over an older in-flight publication."
  @spec revoke(user_id :: Ecto.UUID.t()) :: :ok | {:error, term()}
  def revoke(user_id) do
    GenServer.call(__MODULE__, {:revoke, user_id})
    Phoenix.PubSub.broadcast(Ixway.PubSub, topic(), {:managed_identity_revoked, user_id})
  end

  @doc "Returns the cluster topic for managed restrictions and revocations."
  @spec topic() :: String.t()
  def topic, do: "ixway:managed_authority"

  @doc "Closes local managed admission and broadcasts the suspension to peers."
  @spec suspend() :: :ok | {:error, term()}
  def suspend do
    GenServer.call(__MODULE__, :suspend)
    Phoenix.PubSub.broadcast(Ixway.PubSub, topic(), :managed_authority_suspended)
  end

  @doc "Current eligibility for a human or credential custodian, without manufacturing assurance."
  @spec user?(id :: Ecto.UUID.t() | nil) :: boolean()
  def user?(id), do: not managed?() or match?({:ok, _}, member(id))

  @doc "Checks installation eligibility against this boot’s current lease in managed mode."
  @spec installation?() :: boolean()
  def installation?, do: not managed?() or match?({:ok, _}, snapshot())

  @doc "Checks inference permission, distinguishing a denial from unavailable authority."
  @spec inference_ready() :: :ok | :error | {:error, :authority_unavailable}
  def inference_ready do
    if managed?() do
      case snapshot() do
        {:ok, %{inference_allowed: true}} -> :ok
        {:ok, _} -> :error
        error -> error
      end
    else
      :ok
    end
  end

  @doc "Evidence added by the core, never copied from provider or caller claims."
  @spec evidence(id :: Ecto.UUID.t()) :: {:ok, map()} | :error | {:error, :authority_unavailable}
  def evidence(id) do
    if managed?() do
      with {:ok, member} <- member(id) do
        {:ok, Map.take(member, ~w(membership_generation session_epoch))}
      end
    else
      {:ok, %{}}
    end
  end

  @doc "Checks the session’s recorded generation and epoch against current membership in managed mode."
  @spec session?(id :: Ecto.UUID.t(), evidence :: term()) :: boolean()
  def session?(id, evidence) do
    if managed?() do
      with {:ok, current} <- evidence(id),
           true <- is_map(evidence) do
        evidence["managed_authority"] == current
      else
        _ -> false
      end
    else
      true
    end
  end

  @doc "Intersects the current external deadline with an already finite local key projection."
  @spec authorize_key(key :: Ixway.Gateway.Key.t()) ::
          {:ok, Ixway.Gateway.Key.t()} | :error | {:error, :authority_unavailable}
  def authorize_key(key) do
    if managed?() do
      with {:ok, snapshot} <- snapshot(),
           true <- snapshot.inference_allowed,
           true <-
             is_nil(key.authority_valid_until) or
               DateTime.after?(key.authority_valid_until, DateTime.utc_now()),
           :ok <- key_custody(key, snapshot.members) do
        expiry = earliest(key.authority_valid_until, snapshot.expires_at)
        {:ok, %{key | authority_valid_until: expiry}}
      else
        {:error, _} = error -> error
        _ -> :error
      end
    else
      {:ok, key}
    end
  end

  defp key_custody(%{custody_kind: "system"}, _), do: :ok

  defp key_custody(%{custody_kind: "personal", owner_user_id: id} = key, members),
    do: eligible_member(members[id], key.authority_generation)

  defp key_custody(%{custody_kind: "service", service_custodian_user_id: id} = key, members),
    do: eligible_member(members[id], key.authority_generation)

  # A legacy credential has no attributable custodian in a managed installation.
  defp key_custody(_, _), do: :error

  defp eligible_member(%{"eligible" => true, "membership_generation" => generation}, generation),
    do: :ok

  defp eligible_member(_, _), do: :error

  defp member(id) do
    with {:ok, snapshot} <- snapshot(),
         %{"eligible" => true} = member <- snapshot.members[id] do
      {:ok, member}
    else
      {:error, _} = error -> error
      _ -> :error
    end
  end

  defp snapshot do
    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, snapshot}] ->
        cond do
          snapshot.installation_id != Installation.configured()[:expected_id] ->
            {:error, :authority_unavailable}

          System.monotonic_time(:millisecond) >= snapshot.deadline ->
            {:error, :authority_unavailable}

          not DateTime.after?(snapshot.expires_at, DateTime.utc_now()) ->
            {:error, :authority_unavailable}

          snapshot.security_eligible ->
            {:ok, snapshot}

          true ->
            :error
        end

      _ ->
        {:error, :authority_unavailable}
    end
  rescue
    ArgumentError -> {:error, :authority_unavailable}
  end

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :set, :protected, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ixway.PubSub, topic())

    {:ok,
     %{
       boot: Ecto.UUID.generate(),
       challenges: %{},
       pending: %{},
       revision: 0,
       restriction_revision: 0,
       security_fence: 0,
       expiry_tag: nil
     }}
  end

  @impl true
  def handle_call(:challenge, _from, state) do
    state = prune(state)

    if map_size(state.challenges) < 8 do
      nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      deadline = System.monotonic_time(:millisecond) + @lease_ms

      response = %{
        "node_instance" => state.boot,
        "challenge" => nonce,
        "max_validity_ms" => @lease_ms
      }

      {:reply, {:ok, response}, put_in(state.challenges[nonce], deadline)}
    else
      {:reply, {:error, :renewal_capacity}, state}
    end
  end

  def handle_call({:prepare, operation, challenge, snapshot}, _from, state) do
    state = prune(state)
    {challenge_deadline, challenges} = Map.pop(state.challenges, challenge)
    state = %{state | challenges: challenges}

    wall_remaining =
      snapshot.expires_at_ms - System.system_time(:millisecond) - @clock_allowance_ms

    now = System.monotonic_time(:millisecond)

    if is_integer(challenge_deadline) and challenge_deadline > now and wall_remaining > 0 and
         snapshot.node_instance == state.boot and map_size(state.pending) < 8 do
      prepared = %{
        installation_id: snapshot.installation_id,
        revision: snapshot.revision,
        security_fence: state.security_fence,
        deadline: min(challenge_deadline, now + wall_remaining),
        expires_at:
          DateTime.from_unix!(snapshot.expires_at_ms - @clock_allowance_ms, :millisecond),
        security_eligible: snapshot.security_eligible,
        inference_allowed: snapshot.inference_allowed,
        members: snapshot.members
      }

      {:reply, :ok, put_in(state.pending[operation], prepared)}
    else
      {:reply, {:error, :fresh_challenge_required}, state}
    end
  end

  def handle_call({:activate, operation}, _from, state) do
    {snapshot, pending} = Map.pop(state.pending, operation)
    state = %{state | pending: pending}

    if is_map(snapshot) and snapshot.deadline > System.monotonic_time(:millisecond) and
         snapshot.security_fence == state.security_fence and
         snapshot.revision >= max(state.revision, state.restriction_revision) do
      changed = authority_changed?(snapshot)
      :ets.insert(@table, {:snapshot, snapshot})

      if changed do
        Requests.cancel_denied(snapshot)
        notify_local()

        Phoenix.PubSub.broadcast(
          Ixway.PubSub,
          topic(),
          {:managed_restriction,
           Map.take(snapshot, [
             :installation_id,
             :revision,
             :security_eligible,
             :inference_allowed,
             :members
           ])}
        )
      else
        # Ordinary renewal must not invalidate all usable credentials while an
        # asynchronous database refresh catches up. Refresh without granting a
        # new deadline to a previously returned key or session.
        KeyCache.reconcile()
      end

      tag = make_ref()

      Process.send_after(
        self(),
        {:authority_expired, tag},
        max(0, snapshot.deadline - System.monotonic_time(:millisecond))
      )

      {:reply, :ok, %{state | revision: snapshot.revision, expiry_tag: tag}}
    else
      {:reply, {:error, :fresh_challenge_required}, state}
    end
  end

  def handle_call({:revoke, id}, _from, state), do: {:reply, :ok, deny(state, id)}
  def handle_call(:suspend, _from, state), do: {:reply, :ok, suspend_state(state)}

  defp authority_changed?(snapshot) do
    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, previous}] ->
        previous.deadline <= System.monotonic_time(:millisecond) or
          not DateTime.after?(previous.expires_at, DateTime.utc_now()) or
          Map.take(previous, [:installation_id, :security_eligible, :inference_allowed, :members]) !=
            Map.take(snapshot, [
              :installation_id,
              :security_eligible,
              :inference_allowed,
              :members
            ])

      _ ->
        true
    end
  end

  @impl true
  def handle_info({:managed_restriction, restriction}, state),
    do: {:noreply, restrict(state, restriction)}

  def handle_info({:managed_identity_revoked, id}, state), do: {:noreply, deny(state, id)}
  def handle_info(:managed_authority_suspended, state), do: {:noreply, suspend_state(state)}

  def handle_info({:authority_expired, tag}, %{expiry_tag: tag} = state) do
    notify_local()
    {:noreply, state}
  end

  def handle_info({:authority_expired, _}, state), do: {:noreply, state}

  defp suspend_state(state) do
    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, snapshot}] ->
        snapshot = %{snapshot | security_eligible: false}
        :ets.insert(@table, {:snapshot, snapshot})
        Requests.cancel_denied(snapshot)
        notify_local()

      _ ->
        :ok
    end

    %{state | security_fence: state.security_fence + 1}
  end

  defp deny(state, id) do
    Requests.revoke(id)

    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, snapshot}] ->
        :ets.insert(@table, {:snapshot, %{snapshot | members: Map.delete(snapshot.members, id)}})

      _ ->
        :ok
    end

    # The fence invalidates every pending activation. Permanent identity
    # tombstones live in the database; no unbounded per-boot denial list is needed.
    %{state | security_fence: state.security_fence + 1}
  end

  # Peers can restrict an existing snapshot, never import a deadline or grant
  # eligibility. A changed generation requires this node's own fresh renewal.
  defp restrict(state, incoming) do
    if incoming.installation_id == Installation.configured()[:expected_id] and
         incoming.revision >= max(state.revision, state.restriction_revision) do
      restrict_snapshot(incoming)
      %{state | restriction_revision: incoming.revision}
    else
      state
    end
  end

  defp restrict_snapshot(incoming) do
    case :ets.lookup(@table, :snapshot) do
      [{:snapshot, previous}] ->
        members = Map.filter(previous.members, fn {id, p} -> incoming.members[id] == p end)

        restricted = %{
          previous
          | members: members,
            security_eligible: previous.security_eligible and incoming.security_eligible,
            inference_allowed: previous.inference_allowed and incoming.inference_allowed
        }

        if restricted != previous do
          :ets.insert(@table, {:snapshot, restricted})
          Requests.cancel_denied(restricted)
          notify_local()
        end

      _ ->
        :ok
    end
  end

  defp notify_local,
    do:
      Phoenix.PubSub.local_broadcast(
        Ixway.PubSub,
        Ixway.Access.topic(),
        {:access_changed, :all, nil}
      )

  defp prune(state) do
    now = System.monotonic_time(:millisecond)
    challenges = Map.reject(state.challenges, fn {_, deadline} -> deadline <= now end)
    pending = Map.reject(state.pending, fn {_, snapshot} -> snapshot.deadline <= now end)
    %{state | challenges: challenges, pending: pending}
  end

  defp earliest(nil, right), do: right
  defp earliest(left, right), do: if(DateTime.before?(left, right), do: left, else: right)
end
