defmodule IxwayWeb.SharedInferenceManagement do
  @moduledoc "Capability discovery and scoped receipt delivery for a composed inference listener."
  alias Ixway.JSON.Object

  alias Ixway.SharedRuntime.{
    Context,
    InferenceService,
    InferenceSlots,
    ReadService,
    UsageReceipts
  }

  alias IxwayWeb.{MachineApi, SharedRuntimeIngress}
  alias Plug.Conn

  @prefix "/internal/management/v2"
  @capabilities %{
    "shared_text_chat" => 1,
    "native_inference_custody" => 1,
    "inference_outcome_reconciliation" => 1,
    "tenant_inference_evacuation" => 1,
    "inference_boot_evacuation" => 1,
    "inference_usage_receipts" => 1
  }

  @doc "Dispatches supported management requests through the inference listener's boot binding."
  @spec call(conn :: Conn.t(), runtime :: SharedRuntimeIngress.listener()) :: Conn.t()
  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: @prefix <> "/capabilities",
          query_string: ""
        } = conn,
        runtime
      ),
      do: SharedRuntimeIngress.on_boot(conn, runtime, :capabilities_read, &discover/1)

  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: @prefix <> "/usage/receipts",
          query_string: ""
        } = conn,
        runtime
      ),
      do:
        SharedRuntimeIngress.on_boot(
          conn,
          runtime,
          :usage_receipt_read,
          &pending(&1, runtime.adapter)
        )

  def call(
        %{
          scheme: :https,
          method: "POST",
          request_path: @prefix <> "/usage/acknowledge",
          query_string: ""
        } = conn,
        runtime
      ),
      do:
        SharedRuntimeIngress.on_boot(
          conn,
          runtime,
          :usage_receipt_acknowledge,
          &acknowledge(&1, runtime.adapter)
        )

  def call(conn, _), do: MachineApi.reject(conn, 404, "Unknown shared inference route.")

  defp discover(conn) do
    case Context.current() do
      {:ok, ctx} ->
        json(conn, %{
          schema_version: 1,
          tenant_id: ctx.tenant_id,
          storage_era: ctx.storage_era,
          cell_id: ctx.cell_id,
          boot_id: ctx.boot_id,
          capabilities: @capabilities
        })

      _ ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")
    end
  end

  defp pending(conn, adapter) do
    case UsageReceipts.pending(adapter, ReadService.Repo, InferenceSlots.lineage()) do
      {:ok, packet} -> json(conn, packet)
      _ -> MachineApi.reject(conn, 503, "Tenant usage receipts are unavailable.")
    end
  end

  defp acknowledge(conn, adapter) do
    case Conn.read_body(conn, length: 8192, read_timeout: 5_000) do
      {:ok, raw, latest} -> acknowledge_body(latest, adapter, Object.decode_unique(raw))
      {:more, _, latest} -> MachineApi.reject(latest, 413, "Receipt batch is too large.")
      {:error, _} -> MachineApi.reject(conn, 400, "Supply receipt IDs and digests.")
    end
  end

  defp acknowledge_body(conn, adapter, {:ok, %{"receipts" => items} = body})
       when map_size(body) == 1 do
    case UsageReceipts.acknowledge(
           adapter,
           InferenceService.Writer,
           InferenceSlots.lineage(),
           items
         ) do
      :ok ->
        conn |> Conn.put_resp_header("cache-control", "no-store") |> Conn.send_resp(204, "")

      {:error, :invalid_receipts} ->
        MachineApi.reject(conn, 409, "The receipt batch does not match this tenant's evidence.")

      _ ->
        MachineApi.reject(conn, 503, "Tenant usage receipts are unavailable.")
    end
  end

  defp acknowledge_body(conn, _, _),
    do: MachineApi.reject(conn, 400, "Supply receipt IDs and digests.")

  defp json(conn, payload),
    do:
      conn
      |> Conn.put_resp_header("cache-control", "no-store")
      |> Conn.put_resp_content_type("application/json")
      |> Conn.send_resp(200, Jason.encode!(payload))
end
