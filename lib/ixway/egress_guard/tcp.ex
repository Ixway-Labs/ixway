defmodule Ixway.EgressGuard.TCP do
  @moduledoc """
  The connection-time half of `Ixway.EgressGuard`: a `gen_tcp` callback
  module (`tcp_module:` in a Finch pool's `transport_opts`) that resolves a
  customer host again when a connection opens.

  `gen_tcp:connect/4` asks this module for the host's addresses and then
  connects to exactly those, over `:inet_tcp`. So for a host the guard covers
  (`Ixway.EgressGuard.guarded?/1`) the addresses are re-resolved and checked
  here, and a name that rebinds to a private address between save and
  connect is refused with `:eacces` rather than reached. TLS still verifies
  the certificate against the host name, because `:ssl` passes the name, not
  an address, to this module.

  Every other host — a standalone installation, the host's own backends, the
  gateway's loopback clients — resolves exactly as `:inet_tcp` would, so the
  module is safe to install on a shared pool unconditionally. It is called
  once per new connection, never per request. `Ixway.EgressGuard.StrictTCP`
  is the variant for clients that reach only backends and judges.
  """

  @typedoc "Network address or host name passed through the OTP TCP adapter."
  @type host :: :inet.ip_address() | :inet.hostname() | String.t()
  @typedoc "OTP address lookup timer, or false for an infinite timeout."
  @type timer :: reference() | false
  @typedoc "Permitted addresses or the lookup or policy failure."
  @type resolution :: {:ok, [:inet.ip_address()]} | {:error, atom()}

  @doc false
  @spec getaddrs(address :: host(), timer :: timer()) :: resolution()
  def getaddrs(address, timer),
    do: addresses(address, timer, Ixway.EgressGuard.guarded?(address))

  @doc false
  @spec getserv(port :: :inet.port_number() | atom()) ::
          {:ok, :inet.port_number()} | {:error, atom()}
  def getserv(port), do: :inet_tcp.getserv(port)

  @doc false
  @spec connect(
          address :: :inet.ip_address(),
          port :: :inet.port_number(),
          opts :: list(),
          timeout :: timeout()
        ) :: {:ok, :gen_tcp.socket()} | {:error, atom()}
  def connect(address, port, opts, timeout), do: :inet_tcp.connect(address, port, opts, timeout)

  @doc false
  @spec addresses(address :: host(), timer :: timer(), guarded? :: boolean()) :: resolution()
  def addresses(address, _timer, true) do
    case Ixway.EgressGuard.connection_addresses(address) do
      {:ok, addresses} -> {:ok, addresses}
      {:error, _reason} -> {:error, :eacces}
    end
  end

  def addresses(address, timer, false), do: :inet_tcp.getaddrs(address, timer)
end
