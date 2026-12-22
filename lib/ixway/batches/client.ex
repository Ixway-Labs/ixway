defmodule Ixway.Batches.Client do
  @moduledoc """
  Batch execution through the local gateway with the original virtual key.
  No automatic HTTP retries: a transport failure has an unknown execution outcome.
  Response collection is capped at 4 MiB before decoding. Only constructed
  gateway headers and validated routing constraints are sent; callers cannot
  supply a URL, authentication, session identity or queue priority.
  """
  alias Ixway.Gateway.InternalAuth
  @doc "Sends one item through the local gateway using the original token and a bounded timeout."
  @spec execute(map(), String.t(), String.t(), pos_integer()) :: {:ok, map()} | {:error, atom()}
  def execute(request, token, item_id, timeout) do
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    opts = [
      url: gateway_url() <> request["path"],
      json: request["body"],
      headers:
        Map.to_list(Map.get(request, "headers", %{})) ++
          [
            {"x-ixway-key", token},
            {"x-ixway-priority", "batch"},
            {"x-ixway-batch-attempt", nonce},
            {"x-ixway-session-id", "batch:" <> item_id}
          ],
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: timeout,
      request_timeout: timeout,
      into: &collect/2
    ]

    opts = Keyword.merge(opts, Application.get_env(:ixway, __MODULE__, [])[:req_options] || [])

    case Req.post(opts) do
      {:ok, response} ->
        decode_response(response, nonce)

      {:error, _reason} ->
        {:error, :transport_outcome_unknown}
    end
  end

  defp decode_response(%{private: %{batch_overflow: true}}, _nonce),
    do: {:error, :result_too_large}

  defp decode_response(response, nonce) do
    body = IO.iodata_to_binary(response.body || [])

    decoded =
      case Jason.decode(body) do
        {:ok, value} -> value
        _ -> body
      end

    {:ok,
     %{
       "status" => response.status,
       "dispatch_rejected" =>
         response.status == 429 and
           Req.Response.get_header(response, "x-ixway-dispatch-rejected") == [
             InternalAuth.dispatch_receipt(nonce)
           ],
       "body" => decoded,
       "request_id" => List.first(Req.Response.get_header(response, "x-ixway-request-id")),
       "disclosure" => disclosure(response)
     }}
  end

  defp disclosure(response) do
    for name <-
          ~w(x-ixway-request-id x-ixway-session-id x-ixway-resolved-model x-ixway-resolved-backend x-ixway-policy x-ixway-resolution-reason x-ixway-decision-id),
        [value | _] <- [Req.Response.get_header(response, name)],
        into: %{},
        do: {name, value}
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :batch_bytes, 0) + byte_size(bytes)

    if size > 4_194_304 do
      {:halt, {request, Req.Response.put_private(response, :batch_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:batch_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end

  @doc "Resolves the local gateway URL for batch execution."
  @spec gateway_url() :: String.t()
  def gateway_url do
    port = Keyword.get(IxwayWeb.Endpoint.config(:http) || [], :port, 4_000)
    "http://127.0.0.1:#{port}"
  end
end
