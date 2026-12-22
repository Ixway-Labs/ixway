defmodule Ixway.SharedRuntime.SettlementStore do
  @moduledoc """
  Off-path ledger and receipt custody for a composed tenant writer.

  Submit the original admission and a prepared metadata-only settlement with
  its original request ID. A fresh delegated writer scope can retry from
  another boot in the same tenant storage era. The protected settlement
  fingerprint distinguishes a replay from a changed outcome. Retain the
  original admission and prepared result until the commit is confirmed.
  """

  alias Ixway.Gateway.Key
  alias Ixway.Observe.{Chain, Envelope, Settlement, UsageReceipts}
  alias Ixway.SharedRuntime.{Context, InferencePolicy, KeyAuthority, SQL, WorkClaims}

  @existing """
  SELECT g.id::text, g.tenant_storage_era, g.settlement_fingerprint, g.row_hash, r.digest
  FROM public.gateway_requests AS g
  LEFT JOIN public.usage_receipts AS r ON (r.tenant_id, r.id) = (g.tenant_id, g.id)
  WHERE g.tenant_id = $1::text::uuid AND (g.id = $2::text::uuid OR g.idempotency_key = $3)
  """
  @chain """
  SELECT chain_seq, row_hash FROM public.gateway_requests
  WHERE tenant_id = $1::text::uuid AND chain_id = $2 ORDER BY chain_seq DESC LIMIT 1
  """

  @type confirmation :: %{id: Ecto.UUID.t(), row_hash: binary(), receipt_digest: binary()}

  @doc "Commit the canonical ledger and outbox rows in a single verified SQL transaction."
  @spec append(
          adapter :: module(),
          context :: Context.t(),
          repo :: module(),
          admission :: KeyAuthority.admission(),
          settlement :: Settlement.t()
        ) :: {:ok, confirmation()} | {:error, atom()}
  def append(adapter, context, repo, admission, settlement) do
    with :ok <- Context.validate(adapter, context),
         {:ok, id} <- request_id(context, admission, settlement) do
      fingerprint = fingerprint(admission, settlement)
      transaction(adapter, context, repo, id, settlement, fingerprint, admission)
    end
  end

  defp request_id(
         %Context{purpose: :request_settle, tenant_id: tenant, storage_era: era},
         %{
           scope: {_, _, _, tenant, era, _, _},
           key_id: key_id,
           project_id: project_id,
           credential_version: version
         } = admission,
         %Settlement{
           envelope: %Envelope{
             key:
               %Key{
                 id: key_id,
                 project_id: project_id,
                 credential_version: version,
                 custody_kind: kind,
                 role: nil,
                 raw_capture: false
               } = key,
             request_ids: %{ours: id},
             request_body: nil,
             response_body: nil
           },
           fields: %{
             id: row_id,
             virtual_key_id: row_key,
             project_id: row_project,
             idempotency_key: dedup
           },
           blocks: [],
           response_blocks: [],
           ephemeral_turn: nil,
           routing_handoff: nil
         }
       )
       when is_binary(dedup) and byte_size(dedup) == 32 do
    with true <- matching_custody?(kind, key, admission),
         {:ok, ^id} <- Ecto.UUID.load(row_id),
         {:ok, ^row_key} <- Ecto.UUID.dump(key_id),
         {:ok, ^row_project} <- Ecto.UUID.dump(project_id) do
      {:ok, id}
    else
      _ -> {:error, :invalid_settlement}
    end
  end

  defp request_id(_, _, _), do: {:error, :invalid_settlement}

  defp matching_custody?(kind, key, %{custody: original}) do
    {kind, key.owner_user_id || key.service_custodian_user_id, key.application_id} ==
      {original.kind, original.subject, original.app}
  end

  defp matching_custody?(
         "legacy",
         %{owner_user_id: nil, service_custodian_user_id: nil, application_id: nil},
         _
       ),
       do: true

  defp matching_custody?(_, _, _), do: false

  defp fingerprint(admission, settlement) do
    unsigned = %{id: settlement.fields.id, row_hash: <<0::256>>}
    payload = UsageReceipts.payload(settlement, unsigned)

    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({admission, settlement.fields, payload}, [:deterministic])
    )
  end

  defp transaction(adapter, context, repo, id, settlement, fingerprint, admission) do
    result =
      SQL.transact(adapter, context, repo, :write, fn ->
        with :ok <- original_storage(repo, admission),
             :ok <- WorkClaims.lock(repo, context),
             :ok <- WorkClaims.match_admission(repo, context, id, admission),
             {:ok, chain_id} <- chain_id(repo, context) do
          append_locked(repo, context, chain_id, id, settlement, fingerprint)
        end
      end)

    case result do
      {:ok, _} = result -> result
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :settlement_unavailable}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :settlement_unavailable}
  end

  defp original_storage(repo, %{database_lineage: lineage}),
    do: InferencePolicy.storage(repo, lineage)

  defp original_storage(_repo, _admission), do: :ok

  defp chain_id(repo, context) do
    scope = """
    SELECT chain_id FROM ixway_scope.current_settlement_scope()
    WHERE tenant_id = $1::text::uuid AND storage_era = $2
      AND pg_catalog.row_security_active('public.gateway_requests')
      AND pg_catalog.row_security_active('public.usage_receipts')
    """

    case repo.query(scope, [context.tenant_id, context.storage_era], log: false) do
      {:ok, %{rows: [[chain_id]]}} ->
        {:ok, chain_id}

      _ ->
        {:error, :settlement_unavailable}
    end
  end

  defp append_locked(repo, context, chain_id, id, settlement, fingerprint) do
    case repo.query(@existing, [context.tenant_id, id, settlement.fields.idempotency_key],
           log: false
         ) do
      {:ok, %{rows: []}} -> insert(repo, context, chain_id, id, settlement, fingerprint)
      {:ok, %{rows: rows}} -> replay(rows, id, context.storage_era, fingerprint)
      _ -> {:error, :settlement_unavailable}
    end
  end

  defp replay([[id, era, fingerprint, hash, digest]], id, era, fingerprint)
       when is_binary(digest),
       do: {:ok, %{id: id, row_hash: hash, receipt_digest: digest}}

  defp replay([[id, era, fingerprint, _hash, nil]], id, era, fingerprint),
    do: {:error, :settlement_evidence_unavailable}

  defp replay(_, _, _, _), do: {:error, :settlement_conflict}

  defp insert(repo, context, chain_id, id, settlement, fingerprint) do
    with {:ok, chain} <- chain_tail(repo, context.tenant_id, chain_id) do
      tenant = Ecto.UUID.dump!(context.tenant_id)

      row =
        settlement.fields
        |> Chain.stamp(chain)
        |> Map.merge(%{
          tenant_id: tenant,
          tenant_storage_era: context.storage_era,
          settlement_fingerprint: fingerprint
        })

      receipt = UsageReceipts.outbox_row(settlement, row) |> Map.put(:tenant_id, tenant)
      {1, _} = repo.insert_all("gateway_requests", [row], log: false)
      {1, _} = repo.insert_all("usage_receipts", [receipt], log: false)
      {:ok, %{id: id, row_hash: row.row_hash, receipt_digest: receipt.digest}}
    end
  end

  defp chain_tail(repo, tenant, chain_id) do
    case repo.query(@chain, [tenant, chain_id], log: false) do
      {:ok, %{rows: [[seq, hash]]}} -> {:ok, %{chain_id: chain_id, seq: seq, prev_hash: hash}}
      {:ok, %{rows: []}} -> {:ok, %{chain_id: chain_id, seq: 0, prev_hash: nil}}
      _ -> {:error, :settlement_unavailable}
    end
  end
end
