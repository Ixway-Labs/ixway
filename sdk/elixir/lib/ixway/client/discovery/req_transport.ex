defmodule Ixway.Client.Discovery.ReqTransport do
  @moduledoc false

  @behaviour Ixway.Client.Discovery.Transport

  @impl true
  def get(endpoint, path, credential, options) do
    timeout = Keyword.get(options, :timeout, 10_000)

    headers =
      if credential do
        [{"x-ixway-key", credential}]
      else
        []
      end

    case Req.get(
           url: endpoint <> path,
           headers: headers,
           retry: false,
           # The key header must never follow a redirect to another origin.
           redirect: false,
           receive_timeout: timeout
         ) do
      {:ok, %Req.Response{status: status, body: body}} when is_map(body) ->
        {:ok, status, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:invalid_json, status}}

      {:error, exception} ->
        {:error, {:transport, Exception.message(exception)}}
    end
  end
end
