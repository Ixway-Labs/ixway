defmodule Ixway.Egress.Keepalive do
  @moduledoc """
  What a streamed response sends while it has nothing to say (ADR-0175).

  A streamed response's first byte used to be the upstream's first byte. A
  model that reasons before it writes, or an upstream that queues the
  request, then sends nothing at all — not even a status line — and a proxy
  in front of ixway reads that as a dead origin. Cloudflare answers `524`
  after about 100 s, nginx and most load balancers at 60 s. ixway, which
  cannot see a client leave while it is not writing to it, then generated the
  whole answer for no one and settled it as cancelled.

  So after `gateway.stream_keepalive_ms` of silence on a streamed response
  ixway writes an SSE comment — the one line every SSE parser is required to
  ignore — and writes another every interval until real frames flow. The
  first one commits the response: `200`, `text/event-stream`. It does not
  commit content, so an attempt that later fails can still fail over. Every
  error that would have been an HTTP status from then on is written as the
  dialect's in-band error event instead (`error_frame/2`), which is what the
  streaming contract already promises for an error after the stream started;
  the ledger keeps the error status.

  Comments go to the client only. They are neither upstream bytes nor
  translated output, so they never enter the settlement copy.
  """

  alias Ixway.Egress.StreamEnd
  alias Ixway.Operator.Settings

  @comment ": keepalive\n\n"
  @committed :ixway_stream_committed
  @dialects [:anthropic, :openai_chat, :openai_completions, :responses]

  @doc "The silence after which a comment is written; 0 when off."
  @spec interval_ms() :: non_neg_integer()
  def interval_ms, do: Settings.value!("gateway.stream_keepalive_ms")

  @doc "Whether a request's response may carry keepalives, and at what interval."
  @spec interval_for(stream? :: boolean() | nil, dialect :: atom()) :: pos_integer() | nil
  def interval_for(true, dialect) when dialect in @dialects do
    case interval_ms() do
      0 -> nil
      ms -> ms
    end
  end

  def interval_for(_stream?, _dialect), do: nil

  @doc """
  Commits a pending response and writes the first comment. A client that is
  already gone answers `{:closed, conn}`: Bandit raises from the status-line
  write, and the caller must read that as the client leaving — not as an
  upstream transport failure to fail over from.
  """
  @spec commit(Plug.Conn.t(), dialect :: atom()) :: {:ok | :closed, Plug.Conn.t()}
  def commit(%Plug.Conn{} = conn, dialect) when dialect in @dialects do
    conn =
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.put_resp_header("cache-control", "no-cache")
      |> Plug.Conn.put_resp_header("x-content-type-options", "nosniff")
      |> Plug.Conn.put_resp_header("content-security-policy", "default-src 'none'; sandbox")
      |> Plug.Conn.put_private(@committed, dialect)
      |> Plug.Conn.send_chunked(200)

    beat(conn)
  rescue
    # The status line is written at once and the peer is gone.
    _ in Bandit.TransportError -> {:closed, conn}
  end

  @doc "Writes one comment on a committed response."
  @spec beat(Plug.Conn.t()) :: {:ok | :closed, Plug.Conn.t()}
  def beat(%Plug.Conn{} = conn) do
    case Plug.Conn.chunk(conn, @comment) do
      {:ok, conn} -> {:ok, conn}
      {:error, _reason} -> {:closed, conn}
    end
  end

  @doc "The dialect a keepalive committed this response under, if one did."
  @spec committed_dialect(Plug.Conn.t()) :: atom() | nil
  def committed_dialect(%Plug.Conn{state: :chunked, private: %{@committed => dialect}}),
    do: dialect

  def committed_dialect(%Plug.Conn{}), do: nil

  @doc """
  Writes an error that would have been an HTTP response as the dialect's
  in-band event on a response a keepalive committed. `body` is the error body
  the dialect would have sent: a map, or the upstream's own bytes (decoded
  when they are a JSON object, else carried as the message).
  """
  @spec error_frame(Plug.Conn.t(), body :: map() | binary()) :: Plug.Conn.t()
  def error_frame(%Plug.Conn{} = conn, body) do
    dialect = committed_dialect(conn)

    case Plug.Conn.chunk(conn, StreamEnd.frame(dialect, error_map(dialect, body))) do
      {:ok, conn} -> conn
      {:error, _reason} -> conn
    end
  end

  defp error_map(_dialect, %{} = body), do: body

  defp error_map(dialect, body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} ->
        map

      _not_an_object ->
        {_status, map} = Ixway.Dialect.module!(dialect).error_body(:api_error, body, nil)
        map
    end
  end

  @doc """
  Counts a keepalive that reached the client, on
  `ixway_gateway_stream_keepalives_total`: `phase: :commit` for the one that
  committed a response, `:silence` for each one after it.
  """
  @spec count(:ok | :closed, dialect :: atom(), egress_path :: atom(), :commit | :silence) :: :ok
  def count(:ok, dialect, egress_path, phase) do
    Ixway.Metrics.inc("ixway_gateway_stream_keepalives_total",
      ingress_dialect: dialect,
      egress_path: egress_path,
      phase: phase
    )
  end

  def count(:closed, _dialect, _egress_path, _phase), do: :ok

  @doc "The comment line, for tests and parsers that must skip it."
  @spec comment() :: binary()
  def comment, do: @comment
end
