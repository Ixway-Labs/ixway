defmodule Ixway.EgressGuard.StrictTCP do
  @moduledoc """
  `Ixway.EgressGuard.TCP` for a client that only ever reaches a backend or a
  judge: on a managed installation every host the host's own documents do
  not name is checked when a connection opens
  (`Ixway.EgressGuard.strictly_guarded?/1`), including one not yet saved.
  Installed through `Ixway.EgressGuard.connect_options/1`.
  """

  alias Ixway.EgressGuard.TCP

  @doc false
  @spec getaddrs(address :: TCP.host(), timer :: TCP.timer()) :: TCP.resolution()
  def getaddrs(address, timer),
    do: TCP.addresses(address, timer, Ixway.EgressGuard.strictly_guarded?(address))

  @doc false
  defdelegate getserv(port), to: TCP

  @doc false
  defdelegate connect(address, port, opts, timeout), to: TCP
end
