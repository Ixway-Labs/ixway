defmodule Ixway.LocalInference.Control do
  @moduledoc """
  Standalone-owner writes and authoritative off-path reads for strict grants.

  A grant row is immutable except for its permanent withdrawal. Resource leases
  reserve a whole physical domain for one runtime boot; observing a quiet engine
  never creates such a lease. Reopening a resource changes its generation and
  requires an explicit owner fence, invalidating earlier grants. None of these
  functions is called on a proxied request.
  """
  import Ecto.Query
  alias Ixway.{Access, ManagedPolicy, Repo}
  alias Ixway.Accounts.User
  alias Ixway.Gateway.{Key, Keys, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Contract}
  alias Ixway.LocalInference.{Evidence, Grant, Resource, Runs}

  @max_grants 128

  @doc "Reads the bounded set of current grants, trials and prepared steps for the authority cache."
  @spec snapshot() :: {:ok, map()} | {:error, atom()}
  def snapshot do
    started = System.monotonic_time(:millisecond)
    now = DateTime.utc_now()

    Repo.transaction(
      fn ->
        Repo.query!("SET LOCAL statement_timeout = '3s'")

        grants =
          Repo.all(
            from g in Grant,
              where: is_nil(g.withdrawn_at) and g.expires_at > ^now,
              limit: ^(@max_grants + 1)
          )

        if length(grants) > @max_grants, do: Repo.rollback(:grant_capacity)
        {runs, steps} = Runs.active()
        resources = Repo.all(from r in Resource, limit: ^(@max_grants + 1))
        if length(resources) > @max_grants, do: Repo.rollback(:resource_capacity)

        approvers =
          Enum.map(grants, & &1.approved_by_id) ++
            Enum.map(resources, & &1.approved_by_id) ++ Enum.map(runs, & &1.approved_by_id)

        current_owners =
          Repo.all(
            from u in User,
              where: u.id in ^approvers and u.role == "owner" and u.status == "active",
              select: u.id
          )
          |> MapSet.new()

        grants = Enum.filter(grants, &MapSet.member?(current_owners, &1.approved_by_id))
        legacy = Enum.filter(grants, &(&1.payload["version"] == 1))
        grants = legacy ++ Evidence.eligible(Enum.reject(grants, &(&1.payload["version"] == 1)))
        keys = Enum.map(grants, & &1.key_id) ++ Enum.map(runs, & &1.key_id)
        {projected, _started} = Keys.load_projection(keys)
        resources = Enum.filter(resources, &MapSet.member?(current_owners, &1.approved_by_id))

        %{
          grants: grants,
          runs: runs,
          steps: steps,
          keys: projected,
          resources: resources,
          observed_at: now,
          observed_mono: started
        }
      end,
      timeout: 5_000
    )
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      {:error, :authority_store_unavailable}
  end

  @doc "Records the owner’s reason for withdrawing a grant and removes it from admission after commit."
  @spec withdraw(scope :: term(), grant_id :: String.t(), reason :: String.t()) :: tuple()
  def withdraw(scope, grant_id, reason) do
    with :ok <- owner(scope),
         true <- is_binary(reason) and byte_size(reason) in 1..512 do
      result = owner_transaction(scope, fn -> withdraw_locked(grant_id, reason) end)

      case result do
        {:ok, grant} ->
          Ixway.Commands.after_commit(fn ->
            Authority.withdraw(grant.id)
            Authority.refresh()
          end)

        _ ->
          :ok
      end

      result
    else
      false -> {:error, :invalid_reason}
      error -> error
    end
  end

  @doc "Close admission without asserting that dispatched engine work has stopped."
  @spec close_resource(term(), String.t(), integer(), String.t()) :: tuple()
  def close_resource(scope, key, generation, reason) do
    with :ok <- owner(scope),
         true <- is_binary(reason) and byte_size(reason) in 1..512 do
      result =
        owner_transaction(scope, fn -> close_locked(key, generation, reason) end)

      case result do
        {:ok, resource} ->
          Ixway.Commands.after_commit(fn ->
            Authority.close_resource(resource.key, resource.generation)
            Authority.refresh()
          end)

        _ ->
          :ok
      end

      result
    else
      false -> {:error, :invalid_reason}
      error -> error
    end
  end

  defp close_locked(key, generation, reason) do
    resource = Repo.one(from r in Resource, where: r.key == ^key, lock: "FOR UPDATE")

    if is_nil(resource) or resource.generation != generation,
      do: Repo.rollback(:revision_conflict)

    now = DateTime.utc_now()

    Repo.update_all(
      from(g in Grant, where: g.resource_key == ^key and is_nil(g.withdrawn_at)),
      set: [withdrawn_at: now, withdrawal_reason: reason]
    )

    Repo.update!(Ecto.Changeset.change(resource, state: "closed"))
  end

  @doc "Retire protection only after closed admission, a new gateway runtime and owner fencing evidence."
  @spec retire_resource(term(), String.t(), integer(), map()) :: tuple()
  def retire_resource(scope, key, generation, proof) do
    with :ok <- owner(scope),
         true <- fence_proof?(proof) do
      owner_transaction(scope, fn -> retire_locked(key, generation, proof) end)
    else
      false -> {:error, :fence_evidence_required}
      error -> error
    end
  end

  defp retire_locked(key, generation, proof) do
    resource = Repo.one(from r in Resource, where: r.key == ^key, lock: "FOR UPDATE")

    if is_nil(resource) or resource.generation != generation,
      do: Repo.rollback(:revision_conflict)

    if resource.state != "closed", do: Repo.rollback(:close_resource_first)

    if resource.payload["gateway_runtime_id"] == Authority.runtime_id(),
      do: Repo.rollback(:gateway_restart_required)

    payload =
      resource.payload
      |> Map.merge(proof)
      |> Map.put("retired", true)
      |> Map.put("gateway_runtime_id", Authority.runtime_id())
      |> Map.put("retired_at", DateTime.to_iso8601(DateTime.utc_now()))

    Repo.update!(Ecto.Changeset.change(resource, payload: payload))
  end

  @doc "Off-path topology preflight; historical grants and work holds are never restored by topology alone."
  @spec resource_retired?(String.t()) :: boolean()
  def resource_retired?(key) do
    case Repo.get(Resource, key) do
      %{state: "closed", payload: %{"retired" => true}} -> true
      _ -> false
    end
  end

  defp fence_proof?(proof) when is_map(proof) do
    Enum.all?(~w(gateway_fence_ref engine_fence_ref), fn key ->
      value = proof[key]
      is_binary(value) and byte_size(value) in 1..512 and String.trim(value) != ""
    end)
  end

  defp fence_proof?(_), do: false

  @doc "Reserve an explicitly owned domain. Shared/unknown domains remain closed."
  @spec reserve_resource(scope :: term(), payload :: map(), expected :: integer() | nil) ::
          tuple()
  def reserve_resource(scope, payload, expected \\ nil) do
    with :ok <- owner(scope),
         :ok <- resource_payload(payload) do
      owner_transaction(scope, fn -> reserve_locked(scope, payload, expected) end)
    end
  end

  @doc "Approve a bounded imported evidence reference; this does not run inference."
  @spec approve(
          scope :: term(),
          key_id :: String.t(),
          payload :: map(),
          seconds :: integer(),
          expected_grant :: :new | String.t()
        ) ::
          tuple()
  def approve(scope, key_id, payload, seconds \\ 300, expected_grant \\ :new) do
    issued_mono = System.monotonic_time(:millisecond)

    with :ok <- owner(scope),
         true <- is_integer(seconds) and seconds in 1..300,
         :ok <- Contract.validate(payload),
         :ok <- Evidence.validate(payload) do
      result =
        owner_transaction(scope, fn ->
          approve_locked(scope, key_id, payload, seconds, expected_grant)
        end)

      activate(result, issued_mono + seconds * 1_000)
    else
      false -> {:error, :invalid_lifetime}
      error -> error
    end
  end

  defp activate({:ok, {grant, boot}}, deadline) do
    case Authority.register_issued(grant.id, boot, deadline) do
      :ok ->
        Authority.refresh()
        {:ok, grant}

      {:error, reason} ->
        {:error, {:committed_not_active, grant.id, reason}}
    end
  catch
    :exit, _ -> {:error, {:committed_not_active, grant.id, :authority_unavailable}}
  end

  defp activate(error, _deadline), do: error

  @doc "Requires a current installation owner on a standalone gateway."
  @spec owner(scope :: term()) :: :ok | {:error, atom()}
  def owner(scope) do
    if not ManagedPolicy.managed?() and Access.owner?(scope),
      do: Access.authorize(scope, :configure_gateway),
      else: {:error, :forbidden}
  end

  defp owner_transaction(scope, fun) do
    Repo.transaction(fn ->
      Access.lock!()

      case owner(scope) do
        :ok -> fun.()
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp withdraw_locked(grant_id, reason) do
    case Repo.one(from g in Grant, where: g.id == ^grant_id, lock: "FOR UPDATE") do
      nil ->
        Repo.rollback(:not_found)

      %{withdrawn_at: nil} = grant ->
        grant
        |> Ecto.Changeset.change(withdrawn_at: DateTime.utc_now(), withdrawal_reason: reason)
        |> Repo.update!()

      grant ->
        grant
    end
  end

  defp reserve_locked(scope, payload, expected) do
    key = payload["resource_key"]

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "local-inference:" <> key
    ])

    old = Repo.get(Resource, key)
    current = if old, do: old.generation, else: nil
    if expected != current, do: Repo.rollback(:revision_conflict)

    require_recovery!(old, payload)

    boot = Authority.boot_id()
    if not is_binary(boot), do: Repo.rollback(:authority_unavailable)

    attrs = %{
      approved_by_id: scope.user.id,
      generation: (current || 0) + 1,
      owner_node: Atom.to_string(node()),
      boot_id: boot,
      lease_id: Ecto.UUID.generate(),
      state: resource_state(payload),
      payload:
        payload
        |> Map.put("gateway_runtime_id", Authority.runtime_id())
        |> Map.put("membership_fingerprint", Resource.membership(key)),
      fenced_at: if(old, do: DateTime.utc_now())
    }

    Ecto.Changeset.change(old || struct(Resource, key: key), attrs) |> Repo.insert_or_update!()
  end

  defp require_recovery!(nil, _payload), do: :ok

  defp require_recovery!(old, payload) do
    if old.state != "closed", do: Repo.rollback(:close_resource_first)
    if payload["fence_confirmed"] != true, do: Repo.rollback(:fence_required)

    if old.payload["gateway_runtime_id"] == Authority.runtime_id(),
      do: Repo.rollback(:gateway_restart_required)

    if not fence_proof?(payload), do: Repo.rollback(:fence_evidence_required)
  end

  defp resource_state(%{"direct_work" => work}) when work in ["exclusive", "engine_cap"],
    do: "leased"

  defp resource_state(_payload), do: "closed"

  defp approve_locked(scope, key_id, payload, seconds, expected_grant) do
    key = qualified_key!(key_id)

    with {:ok, project_id} <- Evidence.project(payload),
         true <- project_id == key.project_id,
         {:ok, _} <- Registry.intent_for(payload["entrypoint"], project_id) do
      :ok
    else
      _ -> Repo.rollback(:qualification_project_or_profile_changed)
    end

    resource = approval_resource!(payload["resource_key"])
    now = DateTime.utc_now()

    current =
      Repo.one(
        from g in Grant,
          where: g.key_id == ^key.id and is_nil(g.withdrawn_at) and g.expires_at > ^now,
          order_by: [desc: g.inserted_at],
          limit: 1
      )

    expected = if current, do: current.id, else: :new
    if expected_grant != expected, do: Repo.rollback(:revision_conflict)

    Repo.update_all(from(g in Grant, where: g.key_id == ^key.id and is_nil(g.withdrawn_at)),
      set: [withdrawn_at: now, withdrawal_reason: "replaced by a new reviewed grant"]
    )

    grant =
      Repo.insert!(
        struct(Grant,
          key_id: key.id,
          project_id: key.project_id,
          approved_by_id: scope.user.id,
          resource_key: resource.key,
          resource_generation: resource.generation,
          payload: payload,
          expires_at: DateTime.add(now, seconds, :second),
          inserted_at: now
        )
      )

    {grant, resource.boot_id}
  end

  defp qualified_key!(id) do
    case Repo.one(from k in Key, where: k.id == ^id, lock: "FOR UPDATE") do
      %{status: "qualified"} = key -> key
      _ -> Repo.rollback(:qualified_credential_required)
    end
  end

  defp approval_resource!(key) do
    case Repo.get(Resource, key) do
      %{state: "leased", boot_id: boot} = resource when is_binary(boot) ->
        if boot == Authority.boot_id(),
          do: resource,
          else: Repo.rollback(:resource_recovery_required)

      _ ->
        Repo.rollback(:resource_not_qualified)
    end
  end

  defp resource_proof?(%{"direct_work" => mode} = payload)
       when mode in ["exclusive", "engine_cap"] do
    fence_proof?(payload) and
      Enum.all?([
        bounded?(payload["max_request_bytes"], 65_536),
        bounded?(payload["max_output_tokens"], 4096),
        bounded?(payload["context_tokens"], 262_144),
        bounded?(payload["template_reserve_tokens"], 16_384),
        payload["dialects"] == ["openai_chat"]
      ])
  end

  defp resource_proof?(_), do: true
  defp bounded?(n, max), do: is_integer(n) and n in 1..max

  defp resource_payload(payload) when is_map(payload) do
    with true <- :erlang.external_size(payload) <= 16_384,
         key when is_binary(key) and byte_size(key) in 1..255 <- payload["resource_key"],
         true <- payload["direct_work"] in ["shared", "unknown", "exclusive", "engine_cap"],
         true <- payload["capacity"] == 1,
         ref when is_binary(ref) and byte_size(ref) in 1..512 <- payload["proof_ref"],
         "retain_uncertain" <- payload["cancellation"],
         true <- resource_proof?(payload) do
      :ok
    else
      _ -> {:error, :invalid_resource}
    end
  end

  defp resource_payload(_payload), do: {:error, :invalid_resource}
end
