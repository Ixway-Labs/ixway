defmodule IxwayWeb.Plugs.TelemetryAuth do
  @moduledoc "Project-scoped authentication for delayed execution annotations."

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Execution
  alias Ixway.Security.Bearer
  alias IxwayWeb.ErrorEnvelope

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- token(conn),
         {:ok, credential, project} <- Execution.authenticate(token, "annotations") do
      conn
      |> assign(:execution_credential, credential)
      |> assign(:execution_project, project)
    else
      _unauthorized ->
        conn
        |> ErrorEnvelope.reply(
          :unauthorized,
          "Missing or invalid telemetry credential. Send a project telemetry credential " <>
            "(ixt_…) with the annotations scope as Authorization: Bearer or in the " <>
            "x-ixway-telemetry-key header."
        )
        |> halt()
    end
  end

  defp token(conn) do
    candidates =
      get_req_header(conn, "x-ixway-telemetry-key") ++
        Bearer.tokens(get_req_header(conn, "authorization"))

    case candidates do
      [token | _rest] -> {:ok, token}
      [] -> :error
    end
  end
end
