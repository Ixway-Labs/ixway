defmodule Ixway.Management.Navigation do
  @moduledoc """
  A deployment-supplied portal link, never a redirect or customer return URL.

  Only a credential-free HTTPS URL on an independently configured exact origin
  is rendered. Query strings, fragments, encoded paths, dot segments and browser
  backslash normalization are excluded. No identity, prompt or session value is
  appended. Invalid/missing configuration produces no link; standalone hides it.
  """

  @doc "Returns the deployment-supplied portal destination after origin validation."
  @spec portal_url() :: String.t() | nil
  def portal_url do
    config = Application.get_env(:ixway, __MODULE__, [])

    if Ixway.ManagedPolicy.managed?() do
      case validate(config[:url], config[:origin]) do
        {:ok, url} -> url
        :error -> nil
      end
    end
  end

  @doc "Public registration on the configured Cloud origin of a managed installation."
  @spec registration_url() :: String.t() | nil
  def registration_url do
    origin = Application.get_env(:ixway, __MODULE__, [])[:registration_origin]

    with true <- Ixway.ManagedPolicy.managed?(),
         true <- is_binary(origin),
         {:ok, url} <- validate(String.trim_trailing(origin, "/") <> "/register", origin) do
      url
    else
      _ -> nil
    end
  end

  @doc "Checks the portal destination against the configured origin."
  @spec validate(url :: term(), origin :: term()) :: {:ok, String.t()} | :error
  def validate(url, origin) when is_binary(url) and is_binary(origin) do
    with true <-
           byte_size(url) <= 2048 and byte_size(origin) <= 255 and safe_bytes?(url) and
             safe_bytes?(origin),
         {:ok, uri} <- URI.new(url),
         {:ok, origin} <- URI.new(origin) do
      validate_uris(url, uri, origin)
    else
      _ -> :error
    end
  end

  def validate(_, _), do: :error

  defp validate_uris(url, uri, origin) do
    if https?(uri) and https?(origin) and origin.path in [nil, "", "/"] and
         uri.host == origin.host and uri.port == origin.port and safe_path?(uri.path) do
      {:ok, url}
    else
      :error
    end
  end

  defp https?(uri) do
    uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
      uri.userinfo == nil and uri.query == nil and uri.fragment == nil and
      is_integer(uri.port) and uri.port in 1..65_535 and
      Regex.match?(~r/\A[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)*\z/, uri.host)
  end

  defp safe_bytes?(url),
    do: Regex.match?(~r/\A[\x21-\x7e]+\z/, url) and not String.contains?(url, ["\\", "%"])

  defp safe_path?(nil), do: true
  defp safe_path?(path), do: Regex.match?(~r/\A(?:\/[a-zA-Z0-9_-]+)*\/?\z/, path)
end
