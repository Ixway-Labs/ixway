defmodule Ixway.ClosingAdapter do
  @moduledoc """
  A `Plug.Conn` adapter that behaves like a client which hangs up mid-stream.

  Plug's test adapter never fails a `chunk/2`, so nothing in the suite
  could exercise the branch that matters most for money: when the client is
  gone, the relay must stop pulling from upstream. Bandit cannot eagerly kill
  the handler on disconnect, so an undetected close means ixway keeps paying
  for tokens nobody will read, for as long as the model keeps generating.

  Delegates everything to the real test adapter except `chunk/2`, which
  succeeds `close_after` times and then returns `{:error, :closed}` — exactly
  what Bandit returns once the socket is gone.
  """

  @behaviour Plug.Conn.Adapter

  @doc "Rewrites a test conn to use this adapter."
  @spec wrap(Plug.Conn.t(), close_after :: non_neg_integer()) :: Plug.Conn.t()
  def wrap(%Plug.Conn{adapter: {Plug.Adapters.Test.Conn, state}} = conn, close_after) do
    counter = :counters.new(1, [])
    %{conn | adapter: {__MODULE__, %{inner: state, counter: counter, close_after: close_after}}}
  end

  @impl true
  def chunk(%{counter: counter, close_after: close_after} = state, body) do
    :counters.add(counter, 1, 1)

    if :counters.get(counter, 1) > close_after do
      {:error, :closed}
    else
      {:ok, sent, inner} = Plug.Adapters.Test.Conn.chunk(state.inner, body)
      {:ok, sent, %{state | inner: inner}}
    end
  end

  @impl true
  def send_chunked(%{inner: inner} = state, status, headers) do
    {:ok, body, inner} = Plug.Adapters.Test.Conn.send_chunked(inner, status, headers)
    {:ok, body, %{state | inner: inner}}
  end

  @impl true
  def send_resp(%{inner: inner} = state, status, headers, body) do
    {:ok, sent, inner} = Plug.Adapters.Test.Conn.send_resp(inner, status, headers, body)
    {:ok, sent, %{state | inner: inner}}
  end

  @impl true
  def send_file(%{inner: inner} = state, status, headers, path, offset, length) do
    {:ok, sent, inner} =
      Plug.Adapters.Test.Conn.send_file(inner, status, headers, path, offset, length)

    {:ok, sent, %{state | inner: inner}}
  end

  @impl true
  def read_req_body(%{inner: inner} = state, opts) do
    case Plug.Adapters.Test.Conn.read_req_body(inner, opts) do
      {:ok, data, inner} -> {:ok, data, %{state | inner: inner}}
      {:more, data, inner} -> {:more, data, %{state | inner: inner}}
    end
  end

  @impl true
  def inform(%{inner: inner}, status, headers),
    do: Plug.Adapters.Test.Conn.inform(inner, status, headers)

  @impl true
  def upgrade(%{inner: inner}, protocol, opts),
    do: Plug.Adapters.Test.Conn.upgrade(inner, protocol, opts)

  @impl true
  def push(%{inner: inner}, path, headers), do: Plug.Adapters.Test.Conn.push(inner, path, headers)

  @impl true
  def get_peer_data(%{inner: inner}), do: Plug.Adapters.Test.Conn.get_peer_data(inner)

  @impl true
  def get_http_protocol(%{inner: inner}), do: Plug.Adapters.Test.Conn.get_http_protocol(inner)
end
