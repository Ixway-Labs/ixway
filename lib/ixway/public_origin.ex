defmodule Ixway.PublicOrigin do
  @moduledoc """
  The origin every generated absolute link uses, and whether it is safe.

  `priv/runtime.exs` sets the endpoint's `:url` from `IXWAY_PUBLIC_URL`, or
  from `PHX_HOST` served as HTTPS on 443 when that is unset. Plain HTTP works
  only on loopback: production redirects every other host to HTTPS
  (`config/prod.exs` excludes only `localhost` and `127.0.0.1`), and sign-in
  links sent over plain HTTP can be read on the way. So a boot warning names an
  origin that is neither HTTPS nor loopback. It never gates behavior.
  """

  require Logger

  # Exactly the hosts `force_ssl` lets through on plain HTTP in config/prod.exs.
  @loopback_hosts ["localhost", "127.0.0.1"]

  @doc "True when the origin is HTTPS, or plain HTTP on a loopback host."
  @spec secure?(url :: keyword()) :: boolean()
  def secure?(url) when is_list(url) do
    Keyword.get(url, :scheme) == "https" or
      String.downcase(to_string(Keyword.get(url, :host))) in @loopback_hosts
  end

  @doc "Logs a warning when the endpoint origin (by default, the configured one) is not `secure?/1`."
  @spec warn_if_insecure(url :: keyword()) :: :ok
  def warn_if_insecure(
        url \\ :ixway |> Application.get_env(IxwayWeb.Endpoint, []) |> Keyword.get(:url, [])
      ) do
    if not secure?(url) do
      Logger.warning(
        "IXWAY_PUBLIC_URL (#{format(url)}) is neither HTTPS nor loopback. Plain HTTP works " <>
          "only on localhost and 127.0.0.1: other hosts are redirected to HTTPS, and sign-in " <>
          "links sent over plain HTTP can be read in transit. Put an HTTPS proxy (for example " <>
          "Caddy or tailscale serve) in front and set IXWAY_PUBLIC_URL to its https:// origin."
      )
    end

    :ok
  end

  defp format(url) do
    %URI{
      scheme: Keyword.get(url, :scheme, "http"),
      host: Keyword.get(url, :host),
      port: Keyword.get(url, :port)
    }
    |> URI.to_string()
  end
end
