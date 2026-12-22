defmodule Ixway.Intelligence.Verification.Client do
  @moduledoc """
  The node-local transport for fixed compatibility requests admitted by
  Ixway.Intelligence.Verification. The role assertion and listener address
  are derived on the originating node.
  """
  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback

  @timeout 90_000
  @max_bytes 64 * 1024
  @role "intelligence_check"

  @doc "Sends the fixed compatibility request through the node-local gateway for this check session."
  @spec request(body :: map(), session :: String.t()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def request(body, session) do
    opts = Loopback.request_options(timeout_ms: @timeout)

    opts =
      Keyword.merge(opts,
        url: Loopback.gateway_url() <> "/v1/chat/completions",
        json: body,
        headers: InternalAuth.headers(@role) ++ [{"x-ixway-session-id", session}],
        redirect: false,
        retry: false,
        compressed: false,
        decode_body: false,
        into: &collect/2
      )

    Req.post(opts)
  end

  defp collect({:data, bytes}, {req, resp}) do
    size = Map.get(resp.private, :check_bytes, 0) + byte_size(bytes)

    if size > @max_bytes do
      {:halt, {req, Req.Response.put_private(resp, :oversized, true)}}
    else
      {:cont,
       {req,
        %{Req.Response.put_private(resp, :check_bytes, size) | body: [resp.body || [], bytes]}}}
    end
  end
end
