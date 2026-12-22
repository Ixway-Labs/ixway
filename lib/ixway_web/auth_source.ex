defmodule IxwayWeb.AuthSource do
  @moduledoc """
  Resolves the source of browser authentication without changing the socket peer.

  Forwarded addresses are used only when the peer belongs to an explicitly
  configured proxy network. The chain is walked from the peer towards the
  client, stopping at the first untrusted address. Malformed, duplicate or
  oversized headers fall back to the peer. Configure only proxy addresses,
  never the networks occupied by clients, and have the proxy overwrite or
  append the actual client address to `X-Forwarded-For`.

  Internal gateway and metrics authorization continue using `conn.remote_ip`.
  The derived address is only an authentication budget subject.
  """
  import Bitwise
  require Logger

  @max_header_bytes 2048
  @max_hops 16

  @doc "Passes through the authentication source plug's options."
  @spec init(opts :: keyword()) :: keyword()
  def init(opts), do: opts

  @doc "Assigns the resolved authentication source without changing the connection's peer."
  @spec call(conn :: Plug.Conn.t(), opts :: keyword()) :: Plug.Conn.t()
  def call(conn, _opts), do: Plug.Conn.assign(conn, :auth_source, from_conn(conn))

  @doc "Resolves the request address through the configured trusted proxies."
  @spec from_conn(conn :: Plug.Conn.t()) :: :inet.ip_address() | :unknown
  def from_conn(conn), do: resolve(conn.remote_ip, conn.req_headers)

  @doc "Resolves a connected LiveView's authentication source, or returns unknown when peer data is absent."
  @spec for_socket(socket :: Phoenix.LiveView.Socket.t()) :: :inet.ip_address() | :unknown
  def for_socket(%{private: %{connect_info: info}} = socket) when not is_nil(info) do
    from_connect_info(%{
      peer_data: Phoenix.LiveView.get_connect_info(socket, :peer_data),
      x_headers: Phoenix.LiveView.get_connect_info(socket, :x_headers)
    })
  end

  def for_socket(_socket), do: :unknown

  @doc "Applies the same proxy trust rules to the socket's peer and forwarded headers."
  @spec from_connect_info(info :: map() | nil) :: :inet.ip_address() | :unknown
  def from_connect_info(%{peer_data: %{address: peer}} = info),
    do: resolve(peer, Map.get(info, :x_headers) || [])

  def from_connect_info(_), do: :unknown

  defp resolve(peer, headers) do
    peer = canonical(peer)
    networks = Application.get_env(:ixway, :auth_trusted_proxies, [])

    with true <- trusted?(peer, networks),
         [header] <- for({"x-forwarded-for", value} <- headers, do: value),
         true <-
           is_binary(header) and byte_size(header) <= @max_header_bytes and String.valid?(header),
         {:ok, addresses} <- parse_chain(header) do
      Enum.find(Enum.reverse(addresses), peer, &(not trusted?(&1, networks)))
    else
      _ ->
        warn_if_forwarded_by_untrusted_peer(peer, headers, networks)
        peer
    end
  end

  # Forwarding headers from a peer outside IXWAY_AUTH_TRUSTED_PROXIES are
  # ignored. When that is a misconfigured reverse proxy, every client shares
  # the proxy's address and per-source sign-in budgets degrade to one bucket,
  # so say so, at most once an hour.
  @warn_every_ms :timer.hours(1)

  defp warn_if_forwarded_by_untrusted_peer(peer, headers, networks) do
    if not trusted?(peer, networks) and List.keymember?(headers, "x-forwarded-for", 0) do
      now = System.monotonic_time(:millisecond)
      last = :persistent_term.get({__MODULE__, :warned_at}, nil)

      if is_nil(last) or now - last >= @warn_every_ms do
        :persistent_term.put({__MODULE__, :warned_at}, now)

        Logger.warning(
          "Ignoring X-Forwarded-For from a peer that is not in IXWAY_AUTH_TRUSTED_PROXIES; " <>
            "if Ixway runs behind a reverse proxy, per-source sign-in protection is degraded " <>
            "until that proxy's address is listed (see the deployment guide)."
        )
      end
    end

    :ok
  end

  defp parse_chain(header) do
    hops = String.split(header, ",")

    if length(hops) in 1..@max_hops do
      Enum.reduce_while(hops, {:ok, []}, &append_hop/2)
    else
      :error
    end
  end

  defp append_hop(hop, {:ok, addresses}) do
    hop = String.trim(hop)

    with false <- String.contains?(hop, "%"),
         {:ok, address} <- :inet.parse_strict_address(String.to_charlist(hop)) do
      {:cont, {:ok, addresses ++ [canonical(address)]}}
    else
      _ -> {:halt, :error}
    end
  end

  defp trusted?(address, networks) when is_tuple(address) do
    Enum.any?(networks, fn {network, prefix} ->
      tuple_size(address) == tuple_size(network) and
        network_prefix(address, prefix) == network_prefix(network, prefix)
    end)
  end

  defp trusted?(_, _), do: false

  defp network_prefix(address, prefix) do
    width = if tuple_size(address) == 4, do: 8, else: 16

    value =
      address |> Tuple.to_list() |> Enum.reduce(0, fn part, acc -> acc <<< width ||| part end)

    value >>> (tuple_size(address) * width - prefix)
  end

  defp canonical({0, 0, 0, 0, 0, 65_535, first, last}),
    do: {first >>> 8, first &&& 255, last >>> 8, last &&& 255}

  defp canonical(address), do: address
end
