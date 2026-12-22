defmodule IxwayWeb.Plugs.DemoGuard do
  @moduledoc """
  Coarse HTTP boundary for the local, read-only fictional showcase.

  The endpoint installs this before machine ingress. Login and logout still use
  their normal CSRF/session protections. LiveView's websocket transport bypasses
  endpoint plugs, so checked commands also enforce the read-only runtime marker.
  These boundaries support local exploration; they do not qualify public hosting.
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if read_only?() and blocked?(conn) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        403,
        Jason.encode!(%{
          error: %{
            type: "demo_read_only",
            message:
              "The fictional local showcase is read-only. Model calls and changes are disabled."
          }
        })
      )
      |> halt()
    else
      conn
    end
  end

  defp read_only?, do: match?(%{read_only: true}, Application.get_env(:ixway, :demo_runtime))

  defp blocked?(conn) do
    # The router matches `path_info`, which drops empty segments, so `//auth/x`
    # routes to `/auth/x`. Judge the path the router will route.
    path = "/" <> Enum.join(conn.path_info, "/")

    machine =
      IxwayWeb.MachineApi.machine?(path) or IxwayWeb.MachineApi.machine?(conn.request_path)

    # Federated GETs may write attempts and exchange credentials; extension
    # routes are deployment code outside the showcase's checked commands.
    integration = match?([segment | _] when segment in ["auth", "extensions"], conn.path_info)

    machine or integration or
      (conn.method not in ["GET", "HEAD", "OPTIONS"] and
         {conn.method, path} not in [
           {"POST", "/users/log-in"},
           {"DELETE", "/users/log-out"},
           {"POST", "/users/log-out"}
         ])
  end
end
