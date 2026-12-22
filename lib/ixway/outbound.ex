defmodule Ixway.Outbound do
  @moduledoc """
  The defaults every outbound HTTP client to an operator-named destination
  shares: no redirect following, the connection-time `Ixway.EgressGuard`
  check (a no-op outside a managed installation) and a bounded response body.

  A destination an operator or customer names is untrusted. Following its
  redirect would send the request (and, for a same-origin hop, its
  credential) wherever it points, and reading its body unbounded lets it
  exhaust memory. `options/1` returns the request options; `finish/1`
  turns the response into what a caller would have got from Req, or
  `{:error, :response_too_large}`.

  The caps callers pass are far above any legitimate response for that
  client; they exist only to stop an unbounded stream.
  """

  @type result :: {:ok, Req.Response.t()} | {:error, term()}

  @doc """
  Request options to merge before a caller's own (so tests and per-call
  overrides still win): `redirect: false`, the egress connection check, and a
  collector that stops reading after `max_bytes`.
  """
  @spec options(max_bytes :: pos_integer()) :: keyword()
  def options(max_bytes) when is_integer(max_bytes) and max_bytes > 0 do
    [
      redirect: false,
      decode_body: false,
      connect_options: Ixway.EgressGuard.connect_options(),
      into: fn chunk, acc -> collect(chunk, acc, max_bytes) end
    ]
  end

  @doc """
  The same defaults for a client that only reads the status: the body is
  discarded as it arrives, so no response size can cost memory or turn an
  accepted delivery into a failure.
  """
  @spec status_options() :: keyword()
  def status_options do
    [
      redirect: false,
      decode_body: false,
      connect_options: Ixway.EgressGuard.connect_options(),
      into: fn {:data, _chunk}, acc -> {:cont, acc} end
    ]
  end

  @doc """
  The response with its body as one binary, JSON-decoded when it parses, so a
  caller keeps matching on `status` and a decoded `body`. An overflowing body
  is `{:error, :response_too_large}`.
  """
  @spec finish(result :: result()) :: result()
  def finish({:ok, %Req.Response{private: %{outbound_overflow: true}}}),
    do: {:error, :response_too_large}

  def finish({:ok, %Req.Response{body: body} = response}) do
    bytes = IO.iodata_to_binary(body || [])

    decoded =
      case Jason.decode(bytes) do
        {:ok, value} -> value
        {:error, _not_json} -> bytes
      end

    {:ok, %{response | body: decoded}}
  end

  def finish(error), do: error

  defp collect({:data, bytes}, {request, response}, max_bytes) do
    size = Map.get(response.private, :outbound_bytes, 0) + byte_size(bytes)

    if size > max_bytes do
      {:halt, {request, Req.Response.put_private(response, :outbound_overflow, true)}}
    else
      {:cont,
       {request,
        response
        |> Req.Response.put_private(:outbound_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])}}
    end
  end
end
