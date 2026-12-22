defmodule Ixway.Operator.CredentialDestination do
  @moduledoc """
  The rules for a credential an operator binds to a destination they name:
  OTLP metrics push, trace export and labeling endpoints.

    * The credential must be a vault secret stored for the matching purpose
      (`Ixway.Operator.Secrets.fetch_destination/2`), checked when the
      setting is written (`check_write/2`) and again when it is read.
    * A vault credential is never sent over plain `http://` to a host that is
      not loopback (`insecure?/2`), checked when either setting is written and
      again at send time. Credentials the deployment environment supplies are
      not part of this rule. A destination with no credential may use `http://`
      anywhere, so a local or LAN collector or engine keeps working.

  Managed installations own these settings, so the write check does not apply
  there (`Ixway.ManagedPolicy` and `Ixway.EgressGuard` already require https).
  """

  alias Ixway.Operator.{Secret, Secrets, Settings}
  alias Ixway.Repo

  # destination setting => {credential settings, vault purpose}
  @destinations %{
    "metrics.otlp_endpoint" => {["metrics.otlp_bearer_secret"], "export"},
    "execution.export_endpoint" => {["execution.export_bearer_secret"], "export"},
    "extract.base_url" => {["extract.api_key_secret"], "provider"},
    "extract.gateway_url" =>
      {["extract.gateway_key_secret", "extract.classification_key_secret"], "provider"}
  }

  @provider_reference_settings ["gateway.topology", "routing.system_one.profiles"]

  @extraction_credentials ~w(extract.api_key_secret extract.gateway_key_secret extract.classification_key_secret)

  @credentials for {destination, {keys, purpose}} <- @destinations,
                   key <- keys,
                   into: %{},
                   do: {key, {destination, purpose}}

  @doc "The vault purpose a credential setting's secret must be stored for, or nil."
  @spec purpose(key :: term()) :: String.t() | nil
  def purpose(key) do
    case Map.fetch(@credentials, key) do
      {:ok, {_destination, purpose}} -> purpose
      :error -> nil
    end
  end

  @doc """
  How a setting takes part in a credential pairing: `{:destination,
  credential_settings}` for a URL a credential is sent to, `:credential` for the
  secret name, or nil. Only labeling's settings are listed: they are managed
  by `configure_intelligence`, while the OTLP and trace export pairs sit under
  one capability already.
  """
  @spec binding(key :: term()) :: {:destination, [String.t()]} | :credential | nil
  def binding(key) when key in ["extract.base_url", "extract.gateway_url"],
    do: {:destination, @destinations |> Map.fetch!(key) |> elem(0)}

  def binding(key) when key in @extraction_credentials, do: :credential
  def binding(_key), do: nil

  @doc "Whether `key` is a destination or credential setting these rules govern."
  @spec governed?(key :: term()) :: boolean()
  def governed?(key), do: Map.has_key?(@destinations, key) or Map.has_key?(@credentials, key)

  @doc """
  Refuses a write that would leave a credential bound to the wrong kind of
  secret or sendable over plain http. A secret not stored yet is accepted:
  the purpose is enforced again when it is read.
  """
  @spec check_write(key :: term(), value :: term()) :: :ok | {:error, String.t()}
  def check_write(key, value) do
    cond do
      Ixway.ManagedPolicy.managed?() ->
        :ok

      governed?(key) ->
        check(key, value)

      key == "intelligence.connections" ->
        check_connection_references(value)

      key in @provider_reference_settings ->
        check_provider_references(key, value)

      true ->
        :ok
    end
  end

  # A provider backend or judge names a vault secret that is sent to its own
  # base URL. A *new* reference must be a provider-purpose entry, so a writer
  # cannot point a backend at the vault's export or webhook credential.
  # References already stored are left alone, so an unrelated edit to a
  # topology is never blocked by an older one.
  defp check_connection_references(connections) do
    wrong_purpose =
      Enum.any?(connections, fn {_name, row} ->
        is_binary(row["secret"]) and not Secrets.provider_reference_current?(row["secret"])
      end)

    if wrong_purpose,
      do: {:error, "Choose a vault secret stored for the provider purpose."},
      else: :ok
  end

  defp check_provider_references(key, value) do
    existing = key |> Settings.value!() |> provider_references()

    value
    |> provider_references()
    |> Enum.reject(&(&1 in existing))
    |> Enum.find_value(:ok, fn name ->
      case Repo.get(Secret, name) do
        %Secret{purpose: purpose} when purpose != "provider" ->
          {:error, "The secret #{name} is not stored as a provider credential."}

        _absent_or_provider ->
          nil
      end
    end)
  end

  defp provider_references(%{"backends" => backends}) when is_list(backends) do
    backends
    |> Enum.flat_map(fn
      %{} = backend ->
        credentials = for %{} = credential <- List.wrap(backend["credentials"]), do: credential
        Enum.map([backend | credentials], & &1["auth"])

      _other ->
        []
    end)
    |> Enum.flat_map(fn
      %{"secret" => name} when is_binary(name) -> [name]
      _other -> []
    end)
    |> Enum.uniq()
  end

  defp provider_references(profiles) when is_map(profiles) do
    for {_name, %{"credential" => %{"secret" => name}}} <- profiles, is_binary(name), do: name
  end

  defp provider_references(_other), do: []

  defp check(key, value) when is_map_key(@credentials, key) do
    {destination, purpose} = Map.fetch!(@credentials, key)

    with :ok <- purpose_matches(value, purpose) do
      if set?(value),
        do: refuse_insecure(Settings.value!(destination), destination),
        else: :ok
    end
  end

  defp check(key, url) do
    {credentials, _purpose} = Map.fetch!(@destinations, key)

    if Enum.any?(credentials, &set?(Settings.value!(&1))),
      do: refuse_insecure(url, key),
      else: :ok
  end

  defp set?(name), do: is_binary(name) and name != ""

  defp purpose_matches(name, purpose) do
    case set?(name) && Repo.get(Secret, name) do
      %Secret{purpose: other} when other != purpose ->
        {:error, "That secret is not stored as a #{purpose} credential."}

      _unset_absent_or_matching ->
        :ok
    end
  end

  defp refuse_insecure(url, setting) do
    if insecure?(url, true),
      do:
        {:error,
         "#{setting} must use https:// while a credential is attached; " <>
           "plain http is accepted only for loopback or with no credential."},
      else: :ok
  end

  @doc """
  Whether sending to `url` would put a credential on a plain-http connection to
  a non-loopback host. Always false when no credential is attached.
  """
  @spec insecure?(url :: term(), credential? :: boolean()) :: boolean()
  def insecure?(url, true) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when is_binary(host) ->
        String.downcase(scheme || "") == "http" and not loopback?(host)

      _other ->
        false
    end
  end

  def insecure?(_url, _credential?), do: false

  @doc "Whether the headers carry a credential."
  @spec credential_headers?(headers :: [{term(), term()}]) :: boolean()
  def credential_headers?(headers) do
    Enum.any?(headers, fn {name, _value} ->
      String.downcase(to_string(name)) in ["authorization", "x-api-key", "api-key"]
    end)
  end

  defp loopback?(host) do
    host = host |> String.downcase() |> String.trim_trailing(".")

    # Only the literal name and literal loopback addresses: a `*.localhost`
    # name goes through the system resolver, which need not answer 127.0.0.1.
    host == "localhost" or
      case :inet.parse_strict_address(String.to_charlist(host)) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, _low}} -> div(high, 256) == 127
        _ -> false
      end
  end
end
