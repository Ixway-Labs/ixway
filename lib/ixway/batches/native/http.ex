defmodule Ixway.Batches.Native.HTTP do
  @moduledoc "Bounded native Batch HTTP. Fixed configured origin, no redirects or implicit retries."

  @doc "Sends a bounded request to the configured provider origin without following redirects or retrying."
  @spec request(map(), atom(), String.t(), keyword()) :: {:ok, term()} | {:error, atom()}
  def request(config, method, path, options \\ []) do
    opts = [
      url: config["url"] <> path,
      method: method,
      headers: headers(config),
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: 30_000,
      request_timeout: 40_000,
      into: &collect/2
    ]

    test_opts = Application.get_env(:ixway, __MODULE__, [])[:req_options] || []

    case Req.request(
           opts
           |> Keyword.merge(Keyword.delete(options, :raw))
           |> Keyword.merge(test_opts)
         ) do
      {:ok, %{private: %{native_overflow: true}}} ->
        {:error, :response_too_large}

      {:ok, %{status: status, body: bytes}} when status in 200..299 ->
        body = IO.iodata_to_binary(bytes || [])
        if Keyword.get(options, :raw, false), do: {:ok, body}, else: Jason.decode(body)

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :provider_rejected}

      _ ->
        {:error, :transport_outcome_unknown}
    end
  end

  @doc "Returns the stored provider headers for one native request."
  @spec headers(config :: map()) :: [{String.t(), String.t()}]
  def headers(config), do: Map.to_list(config["headers"])

  @doc "Only opaque URL-safe provider IDs may become path segments."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id), do: Regex.match?(~r/^[A-Za-z0-9_-]{1,200}$/, id)
  def valid_id?(_), do: false

  @doc "Decodes up to one hundred nonblank JSON lines into provider result maps."
  @spec jsonl(binary()) :: {:ok, [map()]} | {:error, atom()}
  def jsonl(bytes) do
    lines = String.split(bytes, "\n", trim: true)

    if length(lines) <= 100 do
      decode_lines(lines)
    else
      {:error, :invalid_results}
    end
  end

  defp decode_lines(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, row} when is_map(row) and byte_size(line) <= 4_194_304 ->
          {:cont, {:ok, [row | acc]}}

        _ ->
          {:halt, {:error, :invalid_results}}
      end
    end)
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :native_bytes, 0) + byte_size(bytes)

    if size > 16_777_216 do
      {:halt, {request, Req.Response.put_private(response, :native_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:native_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end
end
