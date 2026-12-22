defmodule Ixway.Client.Batches do
  @moduledoc """
  Durable gateway batch submission, status, results and cancellation with one
  Ixway model key. The endpoint is the instance origin, without `/v1`.

  `submit/4` accepts the server's JSON-shaped request map, including the required
  idempotency key. Per-item `headers` accept routing constraints, never credentials
  or priority. Every item executes at batch priority. Provider-native execution
  is explicit through `execution` and subject to the server's stricter policy.

  No operation retries or follows redirects. After an ambiguous submission,
  explicitly resubmit the identical payload with the same idempotency key.
  Never automatically resubmit an interrupted item with a new key. A completed
  batch may contain failed items; inspect status counts and each result.

  Options: `:timeout` (10 seconds by default) and `:req_options` for host-owned
  transport configuration, such as a Req test plug. Results are `{:ok, data}` or
  `{:error, reason}`; HTTP errors include status, error type and Retry-After.
  """

  alias Ixway.Client.Error

  @type result :: {:ok, map()} | {:error, term()}

  @doc "Submits a batch once. Reuse the payload’s idempotency key when reconciling an unknown outcome."
  @spec submit(String.t(), String.t(), map(), keyword()) :: result()
  def submit(endpoint, key, payload, options \\ []),
    do: request(:post, endpoint, key, "/v1/ixway/batches", payload, options)

  @doc "Fetches the current batch status by gateway batch ID."
  @spec fetch(String.t(), String.t(), String.t(), keyword()) :: result()
  def fetch(endpoint, key, id, options \\ []),
    do: request(:get, endpoint, key, path(id), nil, options)

  @doc "Reads the result of one item by its caller-supplied custom ID."
  @spec result(String.t(), String.t(), String.t(), String.t(), keyword()) :: result()
  def result(endpoint, key, id, custom_id, options \\ []),
    do: request(:get, endpoint, key, path(id) <> "/results/" <> segment(custom_id), nil, options)

  @doc "Requests cancellation of unfinished work in a batch."
  @spec cancel(String.t(), String.t(), String.t(), keyword()) :: result()
  def cancel(endpoint, key, id, options \\ []),
    do: request(:post, endpoint, key, path(id) <> "/cancel", %{}, options)

  defp request(method, endpoint, key, path, payload, options) do
    with {:ok, root} <- origin(endpoint),
         true <- is_binary(key) and key != "" do
      opts =
        options
        |> Keyword.get(:req_options, [])
        |> Keyword.merge(
          method: method,
          url: root <> path,
          headers: [{"x-ixway-key", key}],
          retry: false,
          redirect: false,
          receive_timeout: Keyword.get(options, :timeout, 10_000),
          request_timeout: Keyword.get(options, :timeout, 10_000)
        )

      opts = if payload, do: Keyword.put(opts, :json, payload), else: opts

      case Req.request(opts) do
        {:ok, %{status: status, body: %{"data" => data}}}
        when status in 200..299 and is_map(data) ->
          {:ok, data}

        {:ok, response} ->
          {:error,
           {:http, response.status, error_type(response.body),
            List.first(Req.Response.get_header(response, "retry-after"))}}

        {:error, _error} ->
          {:error, :transport_outcome_unknown}
      end
    else
      false -> {:error, :model_key_required}
      error -> error
    end
  end

  defp origin(endpoint) when is_binary(endpoint) do
    uri = URI.parse(endpoint)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
         is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) do
      {:ok, String.trim_trailing(endpoint, "/")}
    else
      {:error, :invalid_endpoint}
    end
  end

  defp origin(_endpoint), do: {:error, :invalid_endpoint}

  defp error_type(body) do
    case Error.from_body(body) do
      %{type: type} -> type
      nil -> nil
    end
  end

  defp path(id), do: "/v1/ixway/batches/" <> segment(id)
  defp segment(value), do: URI.encode(value, &URI.char_unreserved?/1)
end
