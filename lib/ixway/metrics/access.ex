defmodule Ixway.Metrics.Access do
  @moduledoc """
  Who may scrape `/metrics`.

  The rest of this application's operational surface is behind a login for a
  stated reason — the dashboard exposes models, spend, and session ids — and
  a scrape exposes a strict subset of the same information. Shipping it
  wide open by default because that is what exporters usually do would
  quietly contradict the posture every other page here takes.

  So, in order:

  1. `enabled: false` — 404. The endpoint does not exist.
  2. A `scrape_token` is configured — a `Bearer` token must match it, compared
     in constant time. A wrong or absent token is **401**, because a scrape
     misconfiguration should be diagnosable.
  3. No token configured — the peer address must be loopback, RFC1918/RFC4193
     private, or link-local, **and** the request must not carry proxy
     headers that name a client behind a proxy (`Forwarded`, `X-Forwarded-For`,
     `X-Real-IP`). `X-Forwarded-Proto/Host/Port` do not count: sidecars add
     those to direct scrapes. Anything else is
     **404**, not 401: an endpoint that is not on offer should not advertise
     that it exists.

  The peer address is `conn.remote_ip`, the actual socket peer, and
  deliberately **not** `X-Forwarded-For`: that header is spoofable. Behind a
  reverse proxy every peer is the proxy, so the private-range default alone
  would let the whole internet through. A direct scrape (Prometheus on the
  same network) never carries those headers; a request that went through a
  proxy almost always does. A client can only *add* such headers to make
  itself refused, never to gain access. A proxy that sets none of them is
  indistinguishable from a direct peer, so behind a proxy still configure a
  token — that is the only complete answer and `docs/deployment.md` says so.
  `warn_if_exposed/0` says the same at boot when the host looks public.
  """

  alias Ixway.Security.Bearer

  require Logger

  @proxy_headers ~w(forwarded x-forwarded-for x-real-ip)
  @refusal_logged_key {__MODULE__, :proxied_refusal_logged}

  @doc "Whether this connection may read the metrics."
  @spec allow?(Plug.Conn.t()) :: :ok | {:error, :not_found | :unauthorized}
  def allow?(conn) do
    cond do
      not enabled?() -> {:error, :not_found}
      token = configured_token() -> check_token(conn, token)
      not private?(conn.remote_ip) -> {:error, :not_found}
      proxied?(conn) -> refuse_proxied()
      true -> :ok
    end
  end

  @doc """
  Logs a warning when `/metrics` is on without a token and the configured
  host looks public. Called once at boot.
  """
  @spec warn_if_exposed() :: :ok
  def warn_if_exposed do
    host = :ixway |> Application.get_env(IxwayWeb.Endpoint, []) |> Keyword.get(:url, [])
    host = Keyword.get(host, :host)

    if enabled?() and is_nil(configured_token()) and Ixway.PublicHost.public?(host) do
      Logger.warning(
        "/metrics is enabled with no IXWAY_METRICS_SCRAPE_TOKEN and the public host " <>
          "(#{host}) looks public. Without a token it serves any private-range " <>
          "peer that arrives without proxy headers; a reverse proxy that strips " <>
          "them would expose spend and topology data. Set IXWAY_METRICS_SCRAPE_TOKEN " <>
          "or IXWAY_METRICS_ENABLED=false."
      )
    end

    :ok
  end

  # A private peer refused only because of proxy headers is almost always a
  # sidecar or proxy in front of a legitimate scraper: say so, once per boot,
  # so the 404 is diagnosable without letting a client flood the log.
  defp refuse_proxied do
    if :persistent_term.get(@refusal_logged_key, false) == false do
      :persistent_term.put(@refusal_logged_key, true)

      Logger.warning(
        "/metrics refused a private-range peer because the request carried a proxy " <>
          "header (Forwarded, X-Forwarded-For or X-Real-IP) and no " <>
          "IXWAY_METRICS_SCRAPE_TOKEN is set. Set a scrape token to allow scraping " <>
          "through a proxy. This is logged once."
      )
    end

    {:error, :not_found}
  end

  defp proxied?(conn), do: Enum.any?(@proxy_headers, &(Plug.Conn.get_req_header(conn, &1) != []))

  @doc "Whether the endpoint is mounted at all."
  @spec enabled?() :: boolean()
  def enabled?, do: Ixway.Metrics.config(:enabled, true)

  defp configured_token do
    case Ixway.Metrics.config(:scrape_token, nil) do
      token when is_binary(token) and token != "" -> token
      _absent -> nil
    end
  end

  defp check_token(conn, token) do
    presented =
      conn
      |> Plug.Conn.get_req_header("authorization")
      |> Bearer.tokens()
      |> List.first("")

    if Plug.Crypto.secure_compare(hash(presented), hash(token)) do
      :ok
    else
      {:error, :unauthorized}
    end
  end

  # Hashing first so `secure_compare/2`'s equal-length requirement holds for
  # any presented value: comparing raw strings of different lengths returns
  # early and leaks the token's length.
  defp hash(value), do: :crypto.hash(:sha256, value)

  @doc false
  @spec private?(:inet.ip_address()) :: boolean()
  def private?({127, _, _, _}), do: true
  def private?({10, _, _, _}), do: true
  def private?({192, 168, _, _}), do: true
  def private?({169, 254, _, _}), do: true
  def private?({172, second, _, _}) when second >= 16 and second <= 31, do: true
  # ::1
  def private?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  # ::ffff:a.b.c.d — an IPv4 peer on a dual-stack listener
  def private?({0, 0, 0, 0, 0, 0xFFFF, ab, cd}) do
    import Bitwise
    private?({ab >>> 8, ab &&& 0xFF, cd >>> 8, cd &&& 0xFF})
  end

  # fc00::/7 unique-local, fe80::/10 link-local
  def private?({first, _, _, _, _, _, _, _}) do
    import Bitwise
    first >>> 9 == 0x7E or (first &&& 0xFFC0) == 0xFE80
  end

  def private?(_address), do: false
end
