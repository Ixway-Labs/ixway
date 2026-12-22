defmodule IxwayWeb.Plugs.SharedScope do
  @moduledoc """
  Keeps a composed tenant request out of installation-local routes.

  A route enters this allowlist after its handlers use verified tenant authority
  and tenant-owned state. Keep denying fallback after a binding has expired.
  """

  @behaviour Plug

  alias Ixway.SharedRuntime.Context
  alias IxwayWeb.MachineApi

  @impl true
  def init(opts), do: opts

  @impl true
  def call(
        %Plug.Conn{method: "GET", path_info: ~w(internal management v2 runtime metrics tenant)} =
          conn,
        _opts
      ),
      do: conn

  def call(conn, _opts) do
    if Context.bound?() do
      MachineApi.reject(conn, 503, "This route is unavailable in the tenant runtime.")
    else
      conn
    end
  end
end
