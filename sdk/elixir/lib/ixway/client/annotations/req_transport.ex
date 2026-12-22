defmodule Ixway.Client.Annotations.ReqTransport do
  @moduledoc false

  @behaviour Ixway.Client.Annotations.Transport

  @impl true
  def post(endpoint, credential, path, payload, options) do
    timeout = Keyword.get(options, :timeout, 10_000)

    case Req.post(
           url: endpoint <> path,
           auth: {:bearer, credential},
           json: payload,
           retry: false,
           receive_timeout: timeout
         ) do
      {:ok, %Req.Response{status: status}} when status in [200, 201, 202] -> :ok
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, exception} -> {:error, {:transport, Exception.message(exception)}}
    end
  end
end
