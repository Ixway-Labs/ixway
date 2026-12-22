defmodule Ixway.PlatformAnalytics.Policy do
  @moduledoc "Independent, primary-store-checked usage collection and delivery consent."
  alias Ixway.Operator.Settings

  @keys ~w(analytics.local_enabled analytics.maintainer_enabled analytics.plausible_endpoint analytics.plausible_domain analytics.maintainer_endpoint analytics.maintainer_bearer_secret analytics.minimum_export_events analytics.retention_days)
  @doc "Lists the settings that govern usage collection, delivery and retention."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "Checks whether either collection path is enabled in the local settings snapshot."
  @spec enabled?() :: boolean()
  def enabled? do
    Settings.value!("analytics.local_enabled") or Settings.value!("analytics.maintainer_enabled")
  end

  @doc "Cached scheduling hint only; current/0 must authorize each delivery against primary consent."
  @spec maintainer_delivery_configured?() :: boolean()
  def maintainer_delivery_configured? do
    Settings.value!("analytics.maintainer_enabled") and
      is_binary(Settings.value!("analytics.maintainer_endpoint"))
  end

  @doc "Loads effective consent and binds each destination to its own settings revisions."
  @spec current() :: map()
  def current do
    values = Settings.current_values(@keys)
    revisions = Settings.revisions(@keys)

    Map.merge(values, %{
      local_generation: generation("analytics.local_enabled", values, revisions),
      maintainer_generation: generation("analytics.maintainer_enabled", values, revisions)
    })
  end

  defp generation(key, values, revisions) do
    destination = if key == "analytics.local_enabled", do: "local", else: "maintainer"

    endpoint_key =
      if destination == "local",
        do: "analytics.plausible_endpoint",
        else: "analytics.maintainer_endpoint"

    related =
      if destination == "local",
        do: [key, endpoint_key, "analytics.plausible_domain"],
        else: [
          key,
          endpoint_key,
          "analytics.maintainer_bearer_secret",
          "analytics.minimum_export_events"
        ]

    {destination, Enum.map(related, &{&1, Map.get(revisions, &1, 0), values[&1]})}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc "Only an explicit HTTPS destination or a loopback HTTP qualification target."
  @spec endpoint?(endpoint :: term()) :: boolean()
  def endpoint?(nil), do: true

  def endpoint?(url) when is_binary(url) do
    uri = URI.parse(url)

    is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) and
      is_binary(uri.host) and uri.host != "" and
      (uri.scheme == "https" or
         (uri.scheme == "http" and uri.host in ~w(localhost 127.0.0.1 ::1)))
  end

  def endpoint?(_), do: false
end
