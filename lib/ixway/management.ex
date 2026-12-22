defmodule Ixway.Management do
  @moduledoc """
  Narrow versioned service interface for this installation. Disabled by default.

  Bootstrap binds only directory trust. It does not bootstrap a human owner,
  activate inference, or claim identity-provisioning support. Capabilities list
  only implemented contracts. Every mutation and its receipt share one short
  transaction, serialized against epoch and placement changes. Receipts are kept
  indefinitely until a separate replay/restore retention policy is qualified.
  """
  alias Ixway.{Installation, Repo}
  alias Ixway.Management.{Assertion, Canonical}

  @doc "Returns the authorized installation’s capabilities, identity and database schema version."
  @spec discover(token :: String.t()) :: {:ok, map()} | {:error, atom()}
  def discover(token) do
    with {:ok, identity} <- identity(),
         {:ok, _} <- Assertion.verify(token, identity, "capabilities:read") do
      [[schema]] = Repo.query!("SELECT COALESCE(max(version),0) FROM schema_migrations").rows

      {:ok,
       %{
         "schema_version" => 1,
         "installation_id" => identity.id,
         "authority_epoch" => identity.authority_epoch,
         "placement_generation" => identity.placement_generation,
         "version" => Application.spec(:ixway, :vsn) |> to_string(),
         "schema_revision" => schema,
         "capabilities" => %{
           "installation_identity" => 1,
           "management_trust" => 2,
           "operation_receipts" => 1,
           "external_identity" => 1,
           "federated_session_policy" => 1,
           "managed_authority" => 1,
           "authority_manifests" => 1,
           "managed_policy" => 1,
           "managed_ownership" => 1,
           "usage_receipts" => 1,
           "usage_policy" => 1,
           "usage_dispatch_custody" => 1,
           "runtime_lifecycle" => 1,
           "runtime_metrics" => 1,
           "scoped_runtime_metrics" => 2,
           "observation_durability" => 1,
           "storage_restore_fence" => 1
         }
       }}
    end
  end

  @doc "Installs initial management trust using the bootstrap credential and expected identity."
  @spec bind(credential :: String.t(), payload :: map()) :: {:ok, map()} | {:error, atom()}
  def bind(
        credential,
        %{
          "installation_id" => _id,
          "operation_id" => op,
          "expected_revision" => 0,
          "trust" => trust
        } = payload
      )
      when map_size(payload) == 4 do
    with {:ok, _} <- Ecto.UUID.cast(op),
         {:ok, _} <- Assertion.validate_trust(trust),
         true <- is_binary(credential) and byte_size(credential) in 43..256,
         :ok <- bind_preflight(credential, payload) do
      Repo.transact(fn ->
        Installation.lock!()

        bind_locked(credential, payload)
      end)
    else
      {:error, :unauthenticated} = error -> error
      _ -> {:error, :invalid_input}
    end
  end

  def bind(_, _), do: {:error, :invalid_input}

  # Reject standalone installs and wrong/expired credentials without the
  # advisory lock. bind_locked/2 repeats the check under the lock.
  defp bind_preflight(credential, %{"installation_id" => id}) do
    with {:ok, %{id: ^id} = identity} <- identity(),
         true <- bootstrap_valid?(credential, identity) do
      :ok
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp bind_locked(credential, %{"installation_id" => id, "operation_id" => op} = payload) do
    with {:ok, %{id: ^id} = identity} <- identity(),
         true <- bootstrap_valid?(credential, identity) do
      receipt(identity, "bootstrap", 0, "trust.bind", op, payload, fn ->
        apply_binding(identity, payload)
      end)
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp apply_binding(%{bound_at: nil, authority_epoch: 0} = identity, payload) do
    Repo.query!(
      "UPDATE installation_identity SET trust=$1, authority_epoch=1, bound_at=timezone('utc',now()) WHERE singleton",
      [payload["trust"]]
    )

    {:ok,
     %{
       "operation_id" => payload["operation_id"],
       "status" => "committed",
       "installation_id" => identity.id,
       "authority_epoch" => 1
     }}
  end

  defp apply_binding(_, _), do: {:error, :bootstrap_consumed}

  @doc "Current installation authority, rechecked inside every write transaction."
  @spec identity() :: {:ok, map()} | {:error, :disabled}
  def identity do
    opts = Installation.configured()

    # Standalone installs answer without touching the database.
    if opts[:mode] == :managed, do: managed_identity(opts), else: {:error, :disabled}
  end

  defp managed_identity(opts) do
    expected_id = opts[:expected_id]

    case Installation.current() do
      %{mode: "managed", id: ^expected_id} = identity -> {:ok, identity}
      _ -> {:error, :disabled}
    end
  end

  @doc """
  Authenticates a service assertion without a transaction or the installation
  lock, so unauthenticated floods cannot queue behind (or hold) that lock.

  Writers must repeat identity and verification under the lock: this answer is
  only a cheap rejection, never the authority for replay or revision checks.
  """
  @spec preflight(token :: term(), scope :: String.t()) :: {:ok, map()} | {:error, atom()}
  def preflight(token, scope) do
    with {:ok, identity} <- identity(),
         {:ok, _claims} <- Assertion.verify(token, identity, scope) do
      {:ok, identity}
    else
      # A standalone install has no management API; readers answer that
      # (404) distinctly from a bad credential (401).
      {:error, :disabled} = disabled -> disabled
      _ -> {:error, :unauthenticated}
    end
  end

  @doc "Runs an implemented command with its signed body digest and durable idempotency identity."
  @spec command(
          token :: String.t(),
          scope :: String.t(),
          kind :: String.t(),
          payload :: map(),
          function :: function()
        ) ::
          {:ok, map()} | {:error, atom()}
  def command(token, scope, kind, %{"operation_id" => operation_id} = payload, function) do
    with {:ok, _} <- Ecto.UUID.cast(operation_id),
         true <- byte_size(Canonical.encode(payload)) <= 32_768,
         {:ok, _} <- preflight(token, scope) do
      Repo.transact(fn ->
        Installation.lock!()

        command_locked(token, scope, kind, payload, function)
      end)
    else
      {:error, :unauthenticated} = error -> error
      # Commands have always answered a disabled install as unauthenticated.
      {:error, :disabled} -> {:error, :unauthenticated}
      _ -> {:error, :invalid_input}
    end
  rescue
    ArgumentError -> {:error, :invalid_input}
  end

  def command(_, _, _, _, _), do: {:error, :invalid_input}

  defp command_locked(token, scope, kind, payload, function) do
    with {:ok, identity} <- identity(),
         {:ok, claims} <- Assertion.verify(token, identity, scope),
         true <- write_claims_match?(claims, kind, payload) do
      receipt(
        identity,
        Assertion.principal_id(identity.trust, claims),
        identity.authority_epoch,
        kind,
        payload["operation_id"],
        payload,
        fn -> function.(identity, claims) end
      )
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp write_claims_match?(claims, kind, payload) do
    claims["jti"] == payload["operation_id"] and claims["operation"] == kind and
      claims["request_sha256"] == Base.encode16(Canonical.digest(payload), case: :lower)
  end

  @doc "Looks up receipts for a specific operation within the authenticated principal’s visibility."
  @spec operation(token :: String.t(), operation_id :: String.t()) ::
          {:ok, map()} | {:error, atom()}
  def operation(token, operation_id) do
    with {:ok, _} <- Ecto.UUID.cast(operation_id),
         {:ok, identity} <- identity(),
         {:ok, claims} <- Assertion.verify(token, identity, "operations:read") do
      Repo.query!(
        "SELECT epoch,kind,encode(request_hash,'hex'),result FROM management_receipts WHERE installation_id=$1::text::uuid AND operation_id=$2::text::uuid AND ((epoch<=$3 AND caller=$4) OR (epoch=0 AND caller='bootstrap')) ORDER BY epoch,kind LIMIT 101",
        [
          identity.id,
          operation_id,
          identity.authority_epoch,
          Assertion.principal_id(identity.trust, claims)
        ]
      ).rows
      |> operation_result(operation_id)
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp operation_result([], _), do: {:error, :not_found}

  defp operation_result(rows, operation_id) when length(rows) <= 100 do
    receipts =
      Enum.map(rows, fn [epoch, kind, hash, result] ->
        %{"epoch" => epoch, "kind" => kind, "request_sha256" => hash, "result" => result}
      end)

    {:ok, %{"operation_id" => operation_id, "receipts" => receipts}}
  end

  defp operation_result(_, _), do: {:error, :reconciliation_required}

  defp receipt(identity, caller, epoch, kind, op, payload, function) do
    hash = Canonical.digest(payload)
    args = [identity.id, caller, epoch, kind, op]

    case Repo.query!(
           "SELECT request_hash,result FROM management_receipts WHERE installation_id=$1::text::uuid AND caller=$2 AND epoch=$3 AND kind=$4 AND operation_id=$5::text::uuid",
           args
         ).rows do
      [[^hash, result]] ->
        {:ok, result}

      [[_, _]] ->
        {:error, :idempotency_conflict}

      [] ->
        with {:ok, result} <- function.() do
          Repo.query!(
            "INSERT INTO management_receipts(installation_id,caller,epoch,kind,operation_id,request_hash,result) VALUES ($1::text::uuid,$2,$3,$4,$5::text::uuid,$6,$7)",
            args ++ [hash, result]
          )

          {:ok, result}
        end
    end
  end

  defp bootstrap_valid?(credential, identity) do
    hash = :crypto.hash(:sha256, credential)

    is_binary(identity.bootstrap_hash) and
      Plug.Crypto.secure_compare(hash, identity.bootstrap_hash) and
      NaiveDateTime.compare(identity.bootstrap_expires_at, NaiveDateTime.utc_now()) == :gt
  end
end
