defmodule Ixway.PublicHost do
  @moduledoc """
  Whether the configured public host (`IXWAY_PUBLIC_URL` or `PHX_HOST`) looks like a publicly reachable name.

  Used only to decide whether a boot-time security warning is worth printing;
  it never gates behavior. Single-label names, `localhost`, `example.com`
  (the unset default), private-range IPs and the usual local suffixes read as
  not public.
  """

  @local_suffixes [".local", ".lan", ".internal", ".home.arpa", ".localdomain"]

  @doc "True when `host` looks publicly reachable."
  @spec public?(host :: term()) :: boolean()
  def public?(host) when is_binary(host) do
    host = String.downcase(host)

    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> not Ixway.Metrics.Access.private?(ip)
      {:error, _not_an_ip} -> named_public?(host)
    end
  end

  def public?(_host), do: false

  defp named_public?(host) do
    cond do
      host in ["", "localhost", "example.com"] -> false
      not String.contains?(host, ".") -> false
      String.ends_with?(host, @local_suffixes) -> false
      true -> true
    end
  end

  @doc "The configured endpoint host, when there is one."
  @spec configured() :: String.t() | nil
  def configured do
    :ixway
    |> Application.get_env(IxwayWeb.Endpoint, [])
    |> Keyword.get(:url, [])
    |> Keyword.get(:host)
  end
end
