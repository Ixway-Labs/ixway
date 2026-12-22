defmodule Ixway.Subscriptions.Poller do
  @moduledoc """
  Opt-in background GETs for normalized JSON or ZAI quota observations. Requests
  use the connection's credential on its HTTPS origin only, without redirects,
  retries or inference. Missing reset times stay unknown. Provider API changes
  fail closed for required-quota connections as observations expire.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 55, fields: [:worker, :args]]

  alias Ixway.Access
  alias Ixway.Gateway.{Backend, Registry, Subscription}
  alias Ixway.Subscriptions.Quota

  @impl true
  def perform(%Oban.Job{args: %{"backend" => id}}) do
    with {:ok, backend} <- Registry.backend(id), do: poll(backend)
    :ok
  end

  def perform(_) do
    for %{subscription: config} = b <- Registry.backends(),
        is_map(config),
        config["adapter"] != "push" and not config["paused"],
        do: %{"backend" => b.id} |> new() |> Oban.insert()

    :ok
  end

  @doc "Fetches quota and publishes it only for the connection identity used to make the request."
  @spec poll(Backend.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def poll(backend, overrides \\ [])

  def poll(%{subscription: config} = backend, overrides) when is_map(config) do
    with {:ok, quota} <- fetch_quota(backend, overrides),
         do: Ixway.Subscriptions.observe(backend.id, quota, Subscription.identity(backend))
  end

  def poll(_, _), do: {:error, :quota_poll_unavailable}

  @doc "Explicit human refresh, rechecked before I/O and before publishing the resulting observation."
  @spec poll_checked(
          caller :: Ixway.Accounts.Scope.t(),
          backend :: Backend.t(),
          overrides :: keyword()
        ) :: {:ok, map()} | {:error, term()}
  def poll_checked(caller, backend, overrides \\ []) do
    with false <- Ixway.Repo.in_transaction?(),
         :ok <- Access.authorize(caller, :operator_manage),
         {:ok, current} <- Registry.backend(backend.id),
         true <- Subscription.identity(current) == Subscription.identity(backend),
         {:ok, quota} <- fetch_quota(current, overrides) do
      Access.with_authority(caller, :operator_manage, nil, fn ->
        Ixway.Subscriptions.observe(current.id, quota, Subscription.identity(current))
      end)
    else
      _ -> {:error, :authority_revoked}
    end
  end

  defp fetch_quota(%{subscription: config} = backend, overrides) when is_map(config) do
    with {:ok, url} <- endpoint(backend),
         {:headers, [_ | _] = headers} <- Backend.resolve_auth(backend),
         {:ok, body} <- request(url, quota_headers(headers, config["adapter"]), overrides),
         {:ok, quota} <- normalize(body, config["adapter"]) do
      {:ok, quota}
    else
      _ -> {:error, :quota_poll_unavailable}
    end
  end

  defp fetch_quota(_, _), do: {:error, :quota_poll_unavailable}

  @doc "Resolves the adapter’s quota path on a permitted HTTPS origin for an active connection."
  @spec endpoint(Backend.t()) :: {:ok, String.t()} | {:error, atom()}
  def endpoint(backend) do
    config = backend.subscription
    uri = URI.parse(backend.base_url || "")

    path =
      if config["adapter"] == "zai",
        do: "/api/monitor/usage/quota/limit",
        else: config["quota_path"]

    if secure_origin?(uri) and permitted_adapter?(config, uri) and
         is_binary(path) and not config["paused"],
       do: {:ok, URI.to_string(%{uri | path: path, query: nil, fragment: nil})},
       else: {:error, :unsupported_quota_endpoint}
  end

  defp secure_origin?(uri),
    do: uri.scheme == "https" and is_binary(uri.host) and is_nil(uri.userinfo)

  defp permitted_adapter?(%{"adapter" => "json"}, _), do: true

  defp permitted_adapter?(%{"adapter" => "zai"}, uri),
    do: uri.host in ["api.z.ai", "open.bigmodel.cn"]

  defp permitted_adapter?(_, _), do: false

  defp request(url, headers, overrides) do
    opts = [
      url: url,
      headers: headers,
      retry: false,
      redirect: false,
      receive_timeout: 5000,
      request_timeout: 8000,
      connect_options: Ixway.EgressGuard.connect_options(timeout: 3000),
      into: &collect/2,
      decode_body: false
    ]

    case Req.get(Keyword.merge(opts, overrides)) do
      {:ok, %{private: %{quota_overflow: true}}} -> {:error, :too_large}
      {:ok, %{status: 200, body: body}} -> body |> IO.iodata_to_binary() |> Jason.decode()
      _ -> {:error, :quota_poll_unavailable}
    end
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :quota_bytes, 0) + byte_size(bytes)

    if size > 65_536 do
      {:halt, {request, Req.Response.put_private(response, :quota_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:quota_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end

  defp normalize(body, "zai"), do: Quota.zai(body, System.system_time(:second))
  defp normalize(body, _), do: Quota.normalize(body, System.system_time(:second))

  defp quota_headers(headers, "zai") do
    token =
      Enum.find_value(headers, fn
        {"x-api-key", value} -> value
        {"authorization", "Bearer " <> value} -> value
        _ -> nil
      end)

    if token, do: [{"authorization", token}], else: []
  end

  defp quota_headers(headers, _), do: headers
end
