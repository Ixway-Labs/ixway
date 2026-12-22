defmodule Ixway.SharedRuntime.UsageReceipts do
  @moduledoc """
  Tenant-scoped delivery of pending receipts from the converted outbox.
  The original receipt payload and digest survive delivery and reassignment.
  """

  alias Ixway.Management.Canonical
  alias Ixway.SharedRuntime.{Context, InferencePolicy, SQL}

  @select """
  WITH scope AS MATERIALIZED (SELECT ixway_scope.current_tenant() AS tenant_id)
  SELECT scope.tenant_id::text, packet.payload, packet.digest
  FROM scope
  LEFT JOIN LATERAL (
    SELECT id, inserted_at, payload, digest
    FROM public.usage_receipts
    WHERE tenant_id = scope.tenant_id AND acknowledged_at IS NULL
    ORDER BY inserted_at, id LIMIT 10
  ) AS packet ON true
  WHERE scope.tenant_id = $1::text::uuid
    AND pg_catalog.row_security_active('public.usage_receipts')
  ORDER BY packet.inserted_at, packet.id
  """

  @doc "Reads the first page of outstanding usage receipts in the adapter’s tenant scope."
  @spec pending(adapter :: module(), repo :: module()) :: {:ok, map()} | {:error, atom()}
  def pending(adapter, repo), do: pending(adapter, repo, nil)

  @doc "Read pending enrolled inference receipts for the current tenant and storage era."
  @spec pending(module(), module(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def pending(adapter, repo, lineage) do
    with {:ok, %Context{purpose: :usage_receipt_read} = context} <- Context.current(adapter),
         {:ok, receipts} <- load(adapter, repo, context, lineage),
         {:ok, ^context} <- Context.current(adapter) do
      {:ok, %{schema_version: 1, tenant_id: context.tenant_id, receipts: receipts}}
    else
      {:error, :receipts_unavailable} = error -> error
      _ -> {:error, :unauthenticated}
    end
  end

  defp load(adapter, repo, context, lineage) do
    read = fn -> read_current(repo, context.tenant_id, lineage) end

    case SQL.transact(adapter, context, repo, :read, read) do
      {:ok, _} = result -> result
      _ -> {:error, :receipts_unavailable}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :receipts_unavailable}
  end

  defp read_current(repo, tenant, nil), do: read_rows(repo, tenant, @select, [tenant])

  defp read_current(repo, tenant, lineage) do
    with :ok <- InferencePolicy.storage(repo, lineage) do
      read_rows(repo, tenant, "SELECT * FROM ixway_scope.pending_inference_receipts()", [])
    end
  end

  defp read_rows(repo, tenant, sql, params) do
    case repo.query(sql, params, log: false) do
      {:ok, %{rows: [[^tenant, nil, nil]]}} -> {:ok, []}
      {:ok, %{rows: [_ | _] = rows}} -> decode(rows, tenant)
      _ -> {:error, :receipts_unavailable}
    end
  end

  @doc "Acknowledge a bounded collection of matching receipt IDs and digests in one transaction."
  @spec acknowledge(module(), module(), String.t(), list()) :: :ok | {:error, atom()}
  def acknowledge(adapter, repo, lineage, items) when is_list(items) and length(items) in 1..50 do
    with {:ok, %Context{purpose: :usage_receipt_acknowledge} = ctx} <- Context.current(adapter),
         :ok <- validate_items(items),
         {:ok, :acknowledged} <-
           SQL.transact(adapter, ctx, repo, :write, fn ->
             acknowledge_current(repo, lineage, items)
           end) do
      :ok
    else
      {:error, :invalid_receipts} = error -> error
      _ -> {:error, :receipts_unavailable}
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :receipts_unavailable}
  end

  def acknowledge(_, _, _, _), do: {:error, :invalid_receipts}

  defp validate_items(items) do
    if Enum.all?(items, &valid_receipt?/1), do: :ok, else: {:error, :invalid_receipts}
  end

  defp valid_receipt?(%{"id" => id, "digest" => digest} = item)
       when map_size(item) == 2 and is_binary(id) and is_binary(digest) and
              byte_size(digest) == 64 do
    Ecto.UUID.cast(id) == {:ok, id} and match?({:ok, _}, Base.decode16(digest, case: :lower))
  end

  defp valid_receipt?(_), do: false

  defp acknowledge_current(repo, lineage, items) do
    with :ok <- InferencePolicy.storage(repo, lineage),
         {:ok, %{rows: [[confirmed]]}} <-
           repo.query("SELECT ixway_scope.acknowledge_inference_receipts($1::jsonb)", [items],
             log: false
           ) do
      if confirmed, do: {:ok, :acknowledged}, else: {:error, :invalid_receipts}
    end
  end

  defp decode(rows, tenant) do
    Enum.reduce_while(rows, {:ok, []}, fn
      [^tenant, payload, digest], {:ok, receipts} when is_map(payload) and is_binary(digest) ->
        if Canonical.digest(payload) == digest,
          do:
            {:cont,
             {:ok, [%{payload: payload, digest: Base.encode16(digest, case: :lower)} | receipts]}},
          else: {:halt, {:error, :receipts_unavailable}}

      _, _ ->
        {:halt, {:error, :receipts_unavailable}}
    end)
    |> case do
      {:ok, receipts} -> {:ok, Enum.reverse(receipts)}
      error -> error
    end
  end
end
