defmodule IxwayWeb.SharedReadEndpoint do
  @moduledoc """
  Tenant reads on the shared mTLS listener. Each route selects its own signed
  purpose. Handlers never dispatch through the installation's router.
  """
  @behaviour Plug

  alias Ixway.Pricing.{PriceRow, Table}

  alias Ixway.SharedRuntime.{
    Context,
    KeyAuthority,
    QueryPolicy,
    ReadService,
    TenantMetrics,
    UsageReceipts
  }

  alias IxwayWeb.{MachineApi, SharedRuntimeIngress}

  @impl true
  def init(runtime), do: runtime

  @impl true
  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: "/internal/management/v2/runtime/metrics/tenant",
          query_string: ""
        } = conn,
        runtime
      ),
      do: SharedRuntimeIngress.on_boot(conn, runtime, :runtime_read, &metrics/1)

  def call(
        %{scheme: :https, method: "GET", request_path: "/internal/management/v2/pricing/rate"} =
          conn,
        runtime
      ),
      do: SharedRuntimeIngress.on_boot(conn, runtime, :pricing_read, &rate/1)

  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: "/internal/management/v2/configuration/query-policy",
          query_string: ""
        } = conn,
        %{adapter: adapter} = runtime
      ) do
    SharedRuntimeIngress.on_boot(conn, runtime, :query_policy_read, &query_policy(&1, adapter))
  end

  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: "/internal/management/v2/gateway/key-admission",
          query_string: ""
        } = conn,
        %{key_check: true} = runtime
      ) do
    SharedRuntimeIngress.on_boot(conn, runtime, :gateway_key_check, &key_check/1)
  end

  def call(
        %{
          scheme: :https,
          method: "GET",
          request_path: "/internal/management/v2/usage/receipts",
          query_string: ""
        } = conn,
        %{adapter: adapter} = runtime
      ) do
    SharedRuntimeIngress.on_boot(
      conn,
      runtime,
      :usage_receipt_read,
      &pending_receipts(&1, adapter)
    )
  end

  def call(conn, _runtime), do: MachineApi.reject(conn, 404, "Unknown shared read route.")

  defp key_check(conn) do
    with [token] <- Plug.Conn.get_req_header(conn, "x-ixway-key"),
         {:ok, _} <- KeyAuthority.verify(token) do
      conn
      |> Plug.Conn.put_resp_header("cache-control", "no-store")
      |> Plug.Conn.send_resp(204, "")
    else
      {:error, :authority_unavailable} ->
        MachineApi.reject(conn, 503, "A current inference key snapshot is unavailable.")

      _ ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")
    end
  end

  defp query_policy(conn, adapter) do
    case QueryPolicy.read(adapter, ReadService.Repo) do
      {:ok, policy} ->
        json(conn, policy)

      {:error, :unauthenticated} ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")

      {:error, :policy_unavailable} ->
        MachineApi.reject(conn, 503, "Tenant query policy is unavailable.")
    end
  end

  defp pending_receipts(conn, adapter) do
    case UsageReceipts.pending(adapter, ReadService.Repo) do
      {:ok, receipts} ->
        json(conn, receipts)

      {:error, :unauthenticated} ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")

      {:error, :receipts_unavailable} ->
        MachineApi.reject(conn, 503, "Tenant usage receipts are unavailable.")
    end
  end

  defp metrics(conn) do
    case TenantMetrics.latest() do
      {:ok, frame} -> json(conn, frame)
      _ -> MachineApi.reject(conn, 503, "A fresh tenant workload window is unavailable.")
    end
  end

  defp rate(%{query_string: query} = conn) when byte_size(query) <= 2048 do
    with [{_, _} | _] = pairs <- Enum.to_list(URI.query_decoder(query)),
         params = Map.new(pairs),
         true <- map_size(params) == length(pairs),
         %{"model" => model, "usage_type" => usage} <- params,
         true <- byte_size(model) in 1..512 and usage in PriceRow.usage_types(),
         true <- Map.keys(params) -- ~w(model usage_type backend_id) == [],
         backend = params["backend_id"],
         true <- is_nil(backend) or byte_size(backend) in 1..512 do
      price(conn, Table.tenant_rate(model, usage, DateTime.utc_now(), backend))
    else
      _ -> invalid_query(conn)
    end
  end

  defp rate(conn), do: invalid_query(conn)

  defp invalid_query(conn),
    do: MachineApi.reject(conn, 400, "Supply a model and a supported usage type.")

  defp price(conn, {:ok, rate}),
    do: json(conn, Map.update!(rate, :usd_per_million, &Decimal.to_string(&1, :normal)))

  defp price(conn, {:error, :pricing_unavailable}),
    do: MachineApi.reject(conn, 503, "A current tenant price snapshot is unavailable.")

  defp price(conn, :unpriced), do: json(conn, %{usd_per_million: nil})

  defp json(conn, payload) do
    case Context.current() do
      {:ok, _} ->
        conn
        |> Plug.Conn.put_resp_header("cache-control", "no-store")
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(payload))

      _ ->
        MachineApi.reject(conn, 401, "Supply a current tenant credential.")
    end
  end
end
