defmodule Ixway.Installation.Restore do
  @moduledoc """
  Deployment-only rebind of a stopped, managed database restored from storage.

  The caller owns an independent authority fence outside the restored database:
  stop every previous writer, reserve a strictly newer authority epoch there,
  and supply the original installation identity and current public trust. This
  function cannot detect an unannounced storage rollback or prove a remote stop.
  It is deliberately absent from the HTTP management command surface.

  A synchronous transaction invalidates restored authentication and local access
  material before recording the new epoch and a permanent receipt. Application
  data, usage evidence and permanent owner-grant tombstones are preserved. Fresh
  external authority must reestablish the current owner; local accounts remain
  suspended for explicit recovery. Replaying the identical deployment operation
  returns its receipt without invalidating credentials created afterward.
  """
  alias Ixway.Gateway.Keys
  alias Ixway.{Installation, Repo}
  alias Ixway.Management.{Assertion, Canonical}
  @fields ~w(authority_epoch installation_id operation_id placement_generation trust version)

  @doc "Version of the offline storage restore contract."
  @spec version() :: 1
  def version, do: 1

  @doc "Validates the offline restore binding and rebinds the stopped managed installation."
  @spec run(map()) :: {:ok, map()} | {:error, atom()}
  def run(binding) do
    cond do
      not valid?(binding) ->
        {:error, :invalid_binding}

      Application.started_applications() |> Enum.any?(fn {name, _, _} -> name == :ixway end) ->
        {:error, :runtime_running}

      Repo.in_transaction?() ->
        {:error, :outer_transaction}

      true ->
        Repo.transact(fn ->
          Repo.query!("SET LOCAL synchronous_commit='on'", [])
          Installation.lock!()
          apply_locked(binding)
        end)
    end
  end

  defp valid?(b) when is_map(b) do
    Enum.sort(Map.keys(b)) == @fields and b["version"] == 1 and
      Enum.all?(~w(installation_id operation_id), &(Ecto.UUID.cast(b[&1]) == {:ok, b[&1]})) and
      Enum.all?(
        ~w(authority_epoch placement_generation),
        &(is_integer(b[&1]) and b[&1] in 1..9_223_372_036_854_775_807)
      ) and
      byte_size(Canonical.encode(b)) <= 16_384 and
      match?({:ok, _}, Assertion.validate_trust(b["trust"]))
  rescue
    _ -> false
  end

  defp valid?(_), do: false

  defp apply_locked(b) do
    id = b["installation_id"]
    epoch = b["authority_epoch"]
    generation = b["placement_generation"]

    case Installation.current() do
      %{
        id: ^id,
        mode: "managed",
        authority_epoch: old,
        placement_generation: previous,
        bound_at: bound
      } = identity
      when not is_nil(bound) ->
        cond do
          Installation.configured()[:expected_id] != id or
              Installation.configured()[:mode] != :managed ->
            {:error, :installation_mismatch}

          epoch < old or generation < previous ->
            {:error, :stale_restore}

          true ->
            receipt_or_apply(identity, b)
        end

      _ ->
        {:error, :installation_mismatch}
    end
  end

  defp receipt_or_apply(identity, %{"authority_epoch" => epoch} = b) do
    digest = Canonical.digest(b)

    rows =
      Repo.query!(
        "SELECT request_hash,result FROM management_receipts WHERE installation_id=$1::text::uuid AND caller='deployment' AND kind='storage.restore' AND operation_id=$2::text::uuid",
        [identity.id, b["operation_id"]]
      ).rows

    case rows do
      [[^digest, result]] when identity.authority_epoch == epoch -> {:ok, result}
      [[_, _]] -> {:error, :restore_conflict}
      [] when epoch <= identity.authority_epoch -> {:error, :stale_restore}
      [] -> commit_restore(identity, b, digest)
    end
  end

  defp commit_restore(identity, b, digest) do
    revoked =
      Repo.query!(
        "UPDATE virtual_keys SET status='revoked',updated_at=timezone('utc',now()) WHERE status<>'revoked' RETURNING id::text,name,project_id::text",
        []
      ).rows

    :ok = Keys.record_revoked_rows(revoked, "restore")
    credentials = length(revoked)

    Repo.query!(
      "UPDATE telemetry_credentials SET status='revoked',updated_at=timezone('utc',now()) WHERE status<>'revoked'",
      []
    )

    Repo.query!(
      "UPDATE automation_identities SET status='revoked',revision=revision+1,updated_at=timezone('utc',now()) WHERE status<>'revoked'",
      []
    )

    Repo.query!(
      "UPDATE mcp_tokens SET status='revoked',revoked_at=timezone('utc',now()),revision=revision+1,updated_at=timezone('utc',now()) WHERE status<>'revoked'",
      []
    )

    Repo.query!("DELETE FROM users_tokens", [])
    Repo.query!("DELETE FROM oidc_login_attempts", [])

    Repo.query!(
      "UPDATE account_invitations SET revoked_at=coalesce(revoked_at,timezone('utc',now()))",
      []
    )

    Repo.query!("DELETE FROM account_access_grants", [])
    Repo.query!("DELETE FROM account_unit_grants", [])

    Repo.query!(
      "UPDATE users SET hashed_password=NULL,totp_secret=NULL,totp_last_step=NULL,role='member',self_content=false,people_read=false,content_read=false,export_aggregate=false,export_content=false,unit_scoped=false,access_version=access_version+1,status=CASE WHEN identity_source='local' THEN 'suspended' ELSE status END,updated_at=timezone('utc',now())",
      []
    )

    Repo.query!("DELETE FROM managed_authority_principals", [])
    Repo.query!("DELETE FROM managed_authority_snapshots", [])
    Repo.query!("DELETE FROM managed_ownership_state", [])

    Repo.query!(
      "UPDATE installation_identity SET authority_epoch=$1,placement_generation=$2,trust=$3,bootstrap_hash=$4,bootstrap_expires_at=timezone('utc',now())-interval '1 second' WHERE singleton",
      [b["authority_epoch"], b["placement_generation"], b["trust"], :crypto.strong_rand_bytes(32)]
    )

    result =
      Map.take(b, ~w(installation_id operation_id authority_epoch placement_generation))
      |> Map.merge(%{
        "version" => 1,
        "credentials_invalidated" => credentials,
        "status" => "committed"
      })

    Repo.query!(
      "INSERT INTO management_receipts(installation_id,caller,epoch,kind,operation_id,request_hash,result) VALUES($1::text::uuid,'deployment',$2,'storage.restore',$3::text::uuid,$4,$5)",
      [identity.id, b["authority_epoch"], b["operation_id"], digest, result]
    )

    {:ok, result}
  end
end
