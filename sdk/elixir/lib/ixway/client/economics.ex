defmodule Ixway.Client.Economics do
  @moduledoc """
  Explicit route quotes, receipts, compaction advice and typed System One calls.
  Endpoint is the instance origin. Requests never retry or follow redirects.
  Results preserve HTTP status (including pending 202) and receipt headers.
  A transport error after evaluation means its billing outcome is unknown.
  Options: `:timeout`, `:req_options`, and `:quote`/`:max_cost_usd` for evaluation.
  `receipt/4` accepts `:receipt_token` for pending reconciliation.

  An HTTP error is still `{:ok, result}` with its status: `result.error` is the
  parsed error envelope (`Ixway.Client.Error`), so branch on
  `result.error.type` and show `result.error.message`. It is `nil` on success.
  `result.data` keeps the whole body, as before.
  """
  alias Ixway.Client.Error

  @type result :: {:ok, map()} | {:error, atom()}

  @doc "Requests a quote for a proposed model call without dispatching that call."
  @spec quote(String.t(), String.t(), map(), keyword()) :: result()
  def quote(endpoint, key, payload, opts \\ []),
    do: request(endpoint, key, "/v1/ixway/quotes", payload, opts)

  @doc "Lists the System One models visible to the supplied key."
  @spec models(String.t(), String.t(), keyword()) :: result()
  def models(endpoint, key, opts \\ []),
    do: request(endpoint, key, "/v1/ixway/system-one/models", nil, opts)

  @doc "Asks the gateway for compaction advice for the proposed request."
  @spec advice(String.t(), String.t(), map(), keyword()) :: result()
  def advice(endpoint, key, payload, opts \\ []),
    do: request(endpoint, key, "/v1/ixway/compaction-advice", payload, opts)

  @doc "Looks up a request by ID, preserving pending status and unknown costs."
  @spec receipt(String.t(), String.t(), String.t(), keyword()) :: result()
  def receipt(endpoint, key, id, opts \\ []),
    do:
      request(
        endpoint,
        key,
        "/v1/ixway/requests/" <> URI.encode(id, &URI.char_unreserved?/1),
        nil,
        opts
      )

  @doc "Submits a System One evaluation once, forwarding any quote and cost ceiling."
  @spec evaluate(String.t(), String.t(), map(), keyword()) :: result()
  def evaluate(endpoint, key, payload, opts \\ []),
    do: request(endpoint, key, "/v1/systemone", payload, opts)

  defp request(endpoint, key, path, payload, opts) do
    if valid_endpoint_and_key?(endpoint, key) do
      endpoint
      |> request_options(key, path, payload, opts)
      |> Req.request()
      |> response_result()
    else
      {:error, :invalid_endpoint_or_key}
    end
  end

  defp valid_endpoint_and_key?(endpoint, key) do
    uri = URI.parse(endpoint)

    uri.scheme in ["http", "https"] and is_binary(uri.host) and is_nil(uri.userinfo) and
      is_nil(uri.query) and is_nil(uri.fragment) and uri.path in [nil, "", "/"] and
      is_binary(key) and key != ""
  end

  defp request_options(endpoint, key, path, payload, opts) do
    req =
      Keyword.merge(opts[:req_options] || [],
        method: if(payload, do: :post, else: :get),
        url: String.trim_trailing(endpoint, "/") <> path,
        headers: [{"x-ixway-key", key} | optional_headers(opts)],
        retry: false,
        redirect: false,
        request_timeout: opts[:timeout] || 10_000,
        receive_timeout: opts[:timeout] || 10_000
      )

    if payload, do: Keyword.put(req, :json, payload), else: req
  end

  defp optional_headers(opts) do
    for {name, field} <- [
          {"x-ixway-quote", :quote},
          {"x-ixway-max-cost-usd", :max_cost_usd},
          {"x-ixway-receipt-token", :receipt_token}
        ],
        value = opts[field],
        is_binary(value),
        do: {name, value}
  end

  defp response_result({:ok, response}) do
    {:ok,
     %{
       status: response.status,
       data: data(response.body),
       error: if(response.status >= 400, do: Error.from_body(response.body)),
       request_id: header(response, "x-ixway-request-id"),
       receipt_url: header(response, "x-ixway-receipt-url"),
       receipt_token: header(response, "x-ixway-receipt-token")
     }}
  end

  defp response_result({:error, _}), do: {:error, :transport_outcome_unknown}

  defp data(%{"data" => value}), do: value
  defp data(value), do: value
  defp header(response, name), do: List.first(Req.Response.get_header(response, name))
end
