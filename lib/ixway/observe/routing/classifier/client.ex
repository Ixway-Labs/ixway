defmodule Ixway.Observe.Routing.Classifier.Client do
  @moduledoc "Headless Lemieux execution for deferred and offline classifier judgments."
  @behaviour Ixway.Gateway.Routing.Classifier.Client
  alias Ixway.Agents.Inference
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback
  alias Ixway.Gateway.Routing.Classifier.Forecast

  @impl true
  def forecast(ask, opts) do
    with {:ok, body} <- Loopback.build_body(ask, opts),
         {:ok, result} <- run(body, opts),
         {:ok, forecast} <- Forecast.decode(result.text) do
      {:ok, Map.put(forecast, :request_id, result.request_id)}
    end
  end

  @doc "Executes a bounded judge prompt; the hot-path loopback never calls here."
  @spec run(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(body, opts) do
    request = Loopback.request_options(opts)
    [%{"content" => prompt}] = body["messages"]

    options =
      [
        model: body["model"],
        base_url: Loopback.gateway_url(),
        headers: request[:headers],
        req_http_options: Keyword.take(request, [:finch, :connect_options, :pool_timeout]),
        params: [max_tokens: body["max_tokens"]],
        timeout_ms: Keyword.get(opts, :timeout_ms, 10_000)
      ]
      |> Keyword.merge(Keyword.take(opts, [:provider]))

    Inference.run(body["system"], prompt, options)
  end
end
