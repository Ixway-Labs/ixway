defmodule Ixway.Management.Trust do
  @moduledoc """
  Explicit trust replacement from the deployment's authenticated release shell.

  This function is deliberately absent from the HTTP management interface. Run
  it in the serving release with `rpc`; an operator must supply a new external
  authority epoch. The replacement and immutable public receipt commit together.
  Every service assertion then uses the current primary trust and epoch. Local
  and peer authority leases are suspended after commit and need fresh challenges.
  Neither a rotation key nor an existing v1 binding creates a new principal.
  """
  alias Ixway.{Installation, ManagedAuthority, Management, Repo}
  alias Ixway.Management.{Assertion, Canonical}

  @fields ~w(operation_id installation_id expected_epoch authority_epoch trust)
  @max_counter 9_223_372_036_854_775_807

  @doc "Replaces management trust from the deployment and suspends the previous authority lease."
  @spec replace_from_deployment(payload :: map()) :: {:ok, map()} | {:error, atom()}
  def replace_from_deployment(payload) do
    with false <- Repo.in_transaction?(),
         :ok <- validate(payload),
         {:ok, result} <- Repo.transact(fn -> replace_locked(payload) end) do
      :ok = ManagedAuthority.suspend()
      {:ok, result}
    else
      true -> {:error, :nested_transaction}
      error -> error
    end
  end

  defp validate(p) when is_map(p) do
    with true <- Enum.sort(Map.keys(p)) == Enum.sort(@fields),
         {:ok, _} <- Ecto.UUID.cast(p["operation_id"]),
         {:ok, _} <- Ecto.UUID.cast(p["installation_id"]),
         true <- is_integer(p["expected_epoch"]) and p["expected_epoch"] in 1..@max_counter,
         true <- is_integer(p["authority_epoch"]) and p["authority_epoch"] in 1..@max_counter,
         true <- p["authority_epoch"] > p["expected_epoch"],
         {:ok, _} <- Assertion.validate_trust(p["trust"]),
         true <- byte_size(Canonical.encode(p)) <= 32_768 do
      :ok
    else
      _ -> {:error, :invalid_input}
    end
  end

  defp validate(_), do: {:error, :invalid_input}

  defp replace_locked(p) do
    Installation.lock!()

    with {:ok, %{id: id} = identity} <- Management.identity(),
         true <- id == p["installation_id"] do
      hash = Canonical.digest(p)
      args = [id, p["authority_epoch"], p["operation_id"]]

      case Repo.query!(
             "SELECT request_hash,result FROM management_receipts WHERE installation_id=$1::text::uuid AND caller='deployment' AND epoch=$2 AND kind='trust.replace' AND operation_id=$3::text::uuid",
             args
           ).rows do
        [[^hash, result]] -> current_replay(identity, p, result)
        [[_, _]] -> {:error, :idempotency_conflict}
        [] -> apply_replacement(identity, p, hash)
      end
    else
      _ -> {:error, :unauthenticated}
    end
  end

  defp current_replay(identity, p, result) do
    if identity.authority_epoch == p["authority_epoch"] and identity.trust == p["trust"],
      do: {:ok, result},
      else: {:error, :superseded}
  end

  defp apply_replacement(%{authority_epoch: epoch} = identity, p, hash) do
    if epoch == p["expected_epoch"] do
      Repo.query!(
        "UPDATE installation_identity SET trust=$1, authority_epoch=$2 WHERE singleton",
        [p["trust"], p["authority_epoch"]]
      )

      Repo.query!(
        "DELETE FROM managed_authority_snapshots WHERE installation_id=$1::text::uuid",
        [identity.id]
      )

      result = %{
        "operation_id" => p["operation_id"],
        "installation_id" => identity.id,
        "status" => "committed",
        "authority_epoch" => p["authority_epoch"],
        "trust_version" => Map.get(p["trust"], "version", 1),
        "trust_sha256" => Base.encode16(Canonical.digest(p["trust"]), case: :lower)
      }

      Repo.query!(
        "INSERT INTO management_receipts(installation_id,caller,epoch,kind,operation_id,request_hash,result) VALUES ($1::text::uuid,'deployment',$2,'trust.replace',$3::text::uuid,$4,$5)",
        [identity.id, p["authority_epoch"], p["operation_id"], hash, result]
      )

      {:ok, result}
    else
      {:error, :revision_conflict}
    end
  end
end
