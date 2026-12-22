defmodule IxwayWeb.Plugs.Retrieval do
  @moduledoc """
  `POST /mcp` — the retrieval channel on the wire.

  Mounted in the endpoint right after `IxwayWeb.Plugs.Gateway`, before
  `Plug.Parsers`, and it claims exactly one path. Authentication is the
  gateway's: `x-ixway-key`, `x-api-key`, or `Authorization: Bearer`,
  resolved from the key ETS — this is a request-path module under the
  ADR-0004 iron rule and `.reach.exs` lists it. The body is read raw and
  decoded here; the protocol lives in `Ixway.Shape.Retrieval`.

  The endpoint exists only while `shaping.retrieval` is on; off, it answers
  a JSON not-found rather than HTML (a client configured
  against this base URL parses every answer as JSON).

  Transport refusals — off, wrong method, no key, an oversized or unreadable
  body — are ixway's error envelope (`IxwayWeb.ErrorEnvelope`, ADR-0136):
  this is ixway's own channel, not a provider dialect, and no client parses
  those bodies by a vendor's rules. A JSON-RPC error *inside* a 200 is the
  protocol's own and is `Ixway.Shape.Retrieval`'s business.
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Gateway.Keys
  alias Ixway.Shape.Retrieval
  alias IxwayWeb.ErrorEnvelope

  @path "/mcp"
  @max_body 64 * 1024

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{} = conn, _opts) do
    if String.trim_trailing(conn.request_path, "/") == @path do
      conn |> serve() |> halt()
    else
      conn
    end
  end

  defp serve(conn) do
    cond do
      not Retrieval.enabled?() ->
        ErrorEnvelope.reply(
          conn,
          :not_found,
          "Retrieval is turned off on this gateway. An operator can turn it on under " <>
            "Gateway › Optimization › Compression."
        )

      conn.method != "POST" ->
        conn
        |> put_resp_header("allow", "POST")
        |> ErrorEnvelope.reply(
          :method_not_allowed,
          "The retrieval channel accepts only POST."
        )

      true ->
        case authenticate(conn) do
          {:ok, key} ->
            handle(conn, key)

          {:error, :authority_unavailable} ->
            conn
            |> put_resp_header("retry-after", "5")
            |> ErrorEnvelope.reply(
              :unavailable,
              "Credential authority is temporarily unavailable. Retry shortly."
            )

          :error ->
            ErrorEnvelope.reply(
              conn,
              :unauthorized,
              "Missing or unrecognised ixway key. Send an active key in the x-ixway-key " <>
                "header, the x-api-key header, or Authorization: Bearer."
            )
        end
    end
  end

  defp handle(conn, key) do
    case read_body(conn, length: @max_body) do
      {:ok, body, conn} ->
        case Jason.decode(body) do
          {:ok, request} -> reply(conn, Retrieval.dispatch(request, key.id))
          {:error, _reason} -> reply(conn, Retrieval.dispatch(nil, key.id))
        end

      {:more, _partial, conn} ->
        ErrorEnvelope.reply(
          conn,
          :payload_too_large,
          "The request body is over #{div(@max_body, 1024)} KB, the most this channel reads."
        )

      {:error, _reason} ->
        ErrorEnvelope.reply(
          conn,
          :malformed_request,
          "The request body could not be read. Send it again."
        )
    end
  end

  defp reply(conn, :accepted), do: send_resp(conn, 202, "")
  defp reply(conn, {:reply, response}), do: json(conn, 200, response)

  # The gateway's three credential headers, in the gateway's order.
  defp authenticate(conn) do
    candidates =
      get_req_header(conn, "x-ixway-key") ++
        get_req_header(conn, "x-api-key") ++ bearer_tokens(conn)

    Enum.find_value(candidates, :error, fn token ->
      case Keys.authenticate(token) do
        {:ok, key} -> {:ok, key}
        {:error, :authority_unavailable} -> {:error, :authority_unavailable}
        :error -> nil
      end
    end)
  end

  defp bearer_tokens(conn) do
    for "Bearer " <> token <- get_req_header(conn, "authorization"), do: token
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
