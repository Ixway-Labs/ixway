defmodule Ixway.EgressGuard.PublicTCP do
  @moduledoc "Connection-time address guard for clients that may only reach public origins."

  alias Ixway.EgressGuard.TCP

  @doc false
  @spec getaddrs(address :: TCP.host(), timer :: TCP.timer()) :: TCP.resolution()
  def getaddrs(address, timer), do: TCP.addresses(address, timer, true)

  @doc false
  defdelegate getserv(port), to: TCP

  @doc false
  defdelegate connect(address, port, opts, timeout), to: TCP
end
