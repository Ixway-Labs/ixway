defmodule IxwayWeb.MetricsController do
  @moduledoc """
  `GET /metrics` — Prometheus/OpenMetrics exposition of `Ixway.Metrics`.

  Access is `Ixway.Metrics.Access`'s decision; the body is
  `Ixway.Metrics.Exposition`'s. Nothing here touches Postgres: the scrape
  reads ETS-resident counters and the in-flight gauges, which is the whole
  of the rule that a scrape may read live state but must not
  become a database amplifier — a picker scraping at 50ms would otherwise be
  a sustained query load nobody asked for.
  """

  use IxwayWeb, :controller

  alias Ixway.Metrics.{Access, Exposition}

  @doc "Serves the configured metrics exposition for this scrape."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, _params) do
    case Access.allow?(conn) do
      :ok -> scrape(conn)
      {:error, :unauthorized} -> send_resp(conn, 401, "unauthorized\n")
      {:error, :not_found} -> send_resp(conn, 404, "not found\n")
    end
  end

  # The content type carries `version=` and `charset=` parameters that
  # `put_resp_content_type/3` would rewrite, and the body is generated text
  # under a text/plain content type — never HTML, so Sobelow's XSS check does
  # not apply.
  # sobelow_skip ["XSS.SendResp"]
  defp scrape(conn) do
    format = conn |> get_req_header("accept") |> List.first() |> Exposition.negotiate()

    conn
    |> put_resp_header("content-type", Exposition.content_type(format))
    |> send_resp(200, Exposition.render(format))
  end
end
