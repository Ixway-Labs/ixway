defmodule IxwayWeb.Plugs.GatewayKeyAuth do
  @moduledoc """
  Virtual-key authentication for the `/v1/ixway/` control surface (ADR-0085
  decision 5).

  The same three credential headers the gateway itself accepts —
  `x-ixway-key`, `x-api-key`, or `Authorization: Bearer` — resolved through
  `Ixway.Gateway.Keys.authenticate/1`, which is an ETS read and nothing else.
  That is deliberate: a routing outcome is asserted by the key that *made*
  the request, so the credential a client already has configured is the one
  that must work, without a second token to mint or a project to belong to.
  `IxwayWeb.Plugs.TelemetryAuth` is the shape this is not — it is scoped to
  a project and keyed by a trace id, which a routing decision has neither of.

  Unlike `IxwayWeb.Plugs.Gateway` and `IxwayWeb.Plugs.Retrieval` this runs
  inside the router, so it is not itself under the ADR-0004 iron rule — but
  it reaches no further than they do, and the controller behind it is the
  layer that may touch Postgres.
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Gateway.Keys
  alias Ixway.Security.Bearer
  alias IxwayWeb.ErrorEnvelope

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    case authenticate(conn) do
      {:ok, key} ->
        assign(conn, :gateway_key, key)

      {:error, :authority_unavailable} ->
        conn
        |> put_resp_header("retry-after", "5")
        |> ErrorEnvelope.reply(
          :unavailable,
          "Credential authority is temporarily unavailable. Retry shortly."
        )
        |> halt()

      :error ->
        conn
        |> ErrorEnvelope.reply(
          :unauthorized,
          "Missing or unrecognised ixway key. Send an active key in the x-ixway-key header, " <>
            "the x-api-key header, or Authorization: Bearer."
        )
        |> halt()
    end
  end

  defp authenticate(conn) do
    candidates =
      get_req_header(conn, "x-ixway-key") ++
        get_req_header(conn, "x-api-key") ++ bearer_tokens(conn)

    Enum.find_value(candidates, :error, fn token ->
      case Keys.authenticate(token) do
        {:ok, key} -> {:ok, key}
        {:error, :authority_unavailable} -> {:error, :authority_unavailable}
        :error -> nil
      end
    end)
  end

  defp bearer_tokens(conn) do
    conn |> get_req_header("authorization") |> Bearer.tokens()
  end
end
