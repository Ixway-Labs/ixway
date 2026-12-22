defmodule Ixway.EgressGuard do
  @moduledoc """
  The egress check a customer-supplied URL must pass on a managed
  installation (ADR-0252 decision 4).

  A managed customer may point a backend, or a System One `endpoint` judge, at
  a URL of their own. The gateway then makes requests to it from inside the
  host's network, so the URL is a server-side request forgery surface: an
  address on the host's private network, its loopback, or a cloud metadata
  service would let a customer reach the host's infrastructure through ixway.
  The check is:

    * **HTTPS only**, with a host and no credentials in the URL;
    * **a public address only**: every address the name resolves to must be
      outside the ranges in `public_address?/1` (private, carrier-grade NAT,
      loopback, link-local and therefore every cloud's `169.254.169.254`,
      unique-local and therefore AWS's `fd00:ec2::254`, documentation,
      multicast, reserved, and the IPv4-mapped, NAT64 and 6to4 forms of any
      of them). `localhost` names are refused without a lookup;
    * **resolved twice**: at save time (`check_url/1`) and again when a
      connection opens (`connection_addresses/1`, through
      `Ixway.EgressGuard.TCP`). The connection uses exactly the addresses the
      second check passed, so a name that answered with a public address when
      it was saved and rebinds to a private one afterwards cannot redirect a
      request.

  `check_url_static/1` applies the rules that need no lookup. It is what a
  read of a stored value can afford; the connection check still resolves.

  The resolver is `:inet` unless `config :ixway, Ixway.EgressGuard,
  resolver: Module` names one exporting `getaddrs/2` (the test seam).
  """

  alias Ixway.ManagedPolicy
  alias Ixway.ManagedPolicy.Gateway

  @refused_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  @refused_v6 [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 128},
    {{0, 0, 0, 0, 0, 0, 0, 1}, 128},
    {{0x64, 0xFF9B, 1, 0, 0, 0, 0, 0}, 48},
    {{0x100, 0, 0, 0, 0, 0, 0, 0}, 64},
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 23},
    {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32},
    {{0x3FFF, 0, 0, 0, 0, 0, 0, 0}, 20},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFEC0, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @type address :: :inet.ip_address()

  @doc """
  Whether `url` may be saved as a customer destination: every rule, with the
  name resolved now. The reason is a sentence safe to show; it never repeats
  the URL, which may carry what an operator should not see echoed.
  """
  @spec check_url(url :: term()) :: :ok | {:error, String.t()}
  def check_url(url) do
    with {:ok, host} <- static(url),
         {:ok, _addresses} <- resolved_public(host, [:inet, :inet6]) do
      :ok
    end
  end

  @doc "The rules that need no lookup: scheme, host, credentials, a literal address, `localhost`."
  @spec check_url_static(url :: term()) :: :ok | {:error, String.t()}
  def check_url_static(url) do
    with {:ok, _host} <- static(url), do: :ok
  end

  @doc """
  The addresses a connection to `address` may use, checked again now: every
  IPv4 answer must be public, and the connection uses only those. A literal
  address is checked as itself. The answer is IPv4 because the connection
  module that calls this connects over `:inet_tcp`.
  """
  @spec connection_addresses(address :: charlist() | String.t() | address()) ::
          {:ok, [address()]} | {:error, String.t()}
  def connection_addresses(address) when is_tuple(address), do: literal_public(address)

  def connection_addresses(address) do
    host = to_string(address)

    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, literal} -> literal_public(literal)
      {:error, _not_literal} -> named_connection(host)
    end
  end

  defp named_connection(host) do
    if localhost?(host),
      do: {:error, refused()},
      else: resolved_public(host, [:inet])
  end

  defp literal_public(address) do
    if public_address?(address) and tuple_size(address) == 4,
      do: {:ok, [address]},
      else: {:error, refused()}
  end

  @doc """
  Whether a connection to `address` on a shared egress pool must pass the
  connection check: on a managed installation, a host a customer named
  (`Ixway.ManagedPolicy.customer_hosts/0`). The host's own backends, provider
  defaults and the gateway's loopback clients share those pools and resolve
  unchecked.
  """
  @spec guarded?(address :: charlist() | String.t() | address()) :: boolean()
  def guarded?(address),
    do: ManagedPolicy.managed?() and host(address) in ManagedPolicy.customer_hosts()

  @doc """
  Whether a dedicated client's connection must pass it: on a managed
  installation, any host the host's own documents do not name. For clients
  that only ever reach a backend or judge — model discovery, quota polling,
  savings measurement, a System One endpoint — and may reach one not yet saved.
  """
  @spec strictly_guarded?(address :: charlist() | String.t() | address()) :: boolean()
  def strictly_guarded?(address),
    do: ManagedPolicy.managed?() and host(address) not in Gateway.deployment_hosts()

  @doc """
  `connect_options` for a `Req` call to a backend or judge: the strict
  connection check installed, merged into `options`.
  """
  @spec connect_options(options :: keyword()) :: keyword()
  def connect_options(options \\ []) do
    Keyword.update(
      options,
      :transport_opts,
      [tcp_module: Ixway.EgressGuard.StrictTCP],
      &Keyword.put(&1, :tcp_module, Ixway.EgressGuard.StrictTCP)
    )
  end

  defp host(address) when is_tuple(address), do: address |> :inet.ntoa() |> to_string()
  defp host(address), do: Gateway.normalize_host(address)

  @doc "Whether `address` is a public unicast address: outside every refused range."
  @spec public_address?(address :: address()) :: boolean()
  def public_address?({a, b, c, d} = address)
      when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
      do: not Enum.any?(@refused_v4, &within?(address, &1, 32))

  # IPv4-mapped (::ffff:0:0/96), NAT64 (64:ff9b::/96) and 6to4 (2002::/16)
  # carry an IPv4 address; the address they reach is that one.
  def public_address?({0, 0, 0, 0, 0, 0xFFFF, high, low}),
    do: public_address?(embedded(high, low))

  def public_address?({0x64, 0xFF9B, 0, 0, 0, 0, high, low}),
    do: public_address?(embedded(high, low))

  def public_address?({0x2002, high, low, _, _, _, _, _}),
    do: public_address?(embedded(high, low))

  def public_address?({_, _, _, _, _, _, _, _} = address),
    do: not Enum.any?(@refused_v6, &within?(address, &1, 128))

  def public_address?(_not_an_address), do: false

  defp embedded(high, low), do: {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}

  defp within?(address, {prefix, bits}, width) when tuple_size(address) == tuple_size(prefix) do
    shift = width - bits
    Bitwise.bsr(to_integer(address), shift) == Bitwise.bsr(to_integer(prefix), shift)
  end

  defp within?(_address, _range, _width), do: false

  defp to_integer(address) when tuple_size(address) == 4,
    do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 * 256 + &1))

  defp to_integer(address),
    do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 * 65_536 + &1))

  defp static(url) when is_binary(url) do
    uri = URI.parse(url)

    cond do
      uri.scheme != "https" -> {:error, "Use an https:// URL."}
      uri.host in [nil, ""] -> {:error, "The URL needs a host name."}
      uri.userinfo != nil -> {:error, "Put credentials in a stored secret, not in the URL."}
      localhost?(uri.host) -> {:error, refused()}
      true -> literal_or_name(uri.host)
    end
  end

  defp static(_url), do: {:error, "Use an https:// URL."}

  defp literal_or_name(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} ->
        if public_address?(address), do: {:ok, host}, else: {:error, refused()}

      {:error, _not_literal} ->
        {:ok, host}
    end
  end

  defp localhost?(host) do
    host = host |> String.downcase() |> String.trim_trailing(".")
    host == "localhost" or String.ends_with?(host, ".localhost")
  end

  # Every family asked must agree: one private answer among public ones is
  # refused rather than filtered, because an answer set that mixes them is a
  # rebinding attempt or a misconfiguration, and either way not a public host.
  defp resolved_public(host, families) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, address} ->
        if public_address?(address), do: {:ok, [address]}, else: {:error, refused()}

      {:error, _not_literal} ->
        addresses = Enum.flat_map(families, &lookup(host, &1))

        cond do
          addresses == [] -> {:error, "The host name does not resolve."}
          Enum.all?(addresses, &public_address?/1) -> {:ok, addresses}
          true -> {:error, refused()}
        end
    end
  end

  defp lookup(host, family) do
    case resolver().getaddrs(String.to_charlist(host), family) do
      {:ok, addresses} -> addresses
      {:error, _reason} -> []
    end
  end

  defp resolver do
    :ixway |> Application.get_env(__MODULE__, []) |> Keyword.get(:resolver, :inet)
  end

  defp refused,
    do:
      "The URL must reach a public address. Private, loopback, link-local and cloud metadata " <>
        "addresses are refused."
end
