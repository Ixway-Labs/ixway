defmodule Ixway.Observe.Extract.Backend.HTTP do
  @moduledoc """
  Shared extraction configuration and provider-error translation.

  Lemieux owns each headless model request — every dialect since ADR-0119,
  which retired the OpenAI client this module used to carry. Oban owns durable
  retries: rate limits retain retry-after, and typed transport failures remain
  snoozes. The native `:provider` configuration is an injection seam for tests.
  """

  @config_key Ixway.Observe.Extract

  require Logger

  alias Ixway.Operator.{CredentialDestination, Secrets, Settings}
  alias Lemieux.Provider.Error

  @doc "The operator's extraction config, `[]` when absent."
  @spec config() :: keyword()
  def config do
    Application.get_env(:ixway, @config_key, [])
    |> put_layered(:backend, "extract.backend", &backend/1)
    |> put_layered(:escalation, "extract.escalation", &backend/1)
    |> put_layered(:model, "extract.model", & &1)
    |> put_layered(:base_url, "extract.base_url", & &1)
    |> put_layered(:remote_gateway_url, "extract.gateway_url", & &1)
    |> put_layered(:include_utility, "extract.include_utility", & &1)
    |> put_layered(:include_compaction, "extract.include_compaction", & &1)
    |> put_layered(:call_policy, "extract.call_policy", & &1)
    |> put_layered(:call_top_n, "extract.call_top_n", & &1)
    |> put_layered(:call_tools, "extract.call_tools", & &1)
    |> put_layered(:call_exclude_tools, "extract.call_exclude_tools", & &1)
    |> put_layered(:call_min_bytes, "extract.call_min_bytes", & &1)
    |> put_layered(:thinking, "extract.thinking", & &1)
    |> put_layered(:session_tier, "extract.session_tier", & &1)
    |> put_layered(:ephemeral, "extract.ephemeral", & &1)
    |> put_layered(:turn_idle_ms, "extract.turn_idle_ms", & &1)
    |> withhold_deployment_keys(:base_url, "extract.base_url", [:api_key])
    |> withhold_deployment_keys(
      :remote_gateway_url,
      "extract.gateway_url",
      [:gateway_key, :classification_key]
    )
    |> put_secret(:api_key, "extract.api_key_secret", :base_url)
    |> put_secret(:gateway_key, "extract.gateway_key_secret", :remote_gateway_url)
    |> put_secret(:classification_key, "extract.classification_key_secret", :remote_gateway_url)
  end

  # A key the deployment supplies (`IXWAY_EXTRACT_API_KEY`,
  # `IXWAY_EXTRACTION_KEY`, ...) belongs to the destination the deployment
  # supplies. When the destination was instead saved in settings, to something
  # other than the deployment's own, whoever saved it has not been vouched for
  # to hold that key, so it is not attached; a vault secret chosen next to the
  # destination (`put_secret/4`) is the way to authenticate to it.
  defp withhold_deployment_keys(config, url_key, setting_key, credential_keys) do
    present = Enum.filter(credential_keys, &Keyword.has_key?(config, &1))

    with [_ | _] <- present,
         {:ok, %{source: :store, value: stored}} <- Settings.resolve(setting_key),
         true <- same_url(stored) != same_url(deployment_url(url_key)) do
      warn_once({:deployment_key, url_key, stored}, fn ->
        "ixway: extraction #{url_key} was changed in settings, so the key from the deployment " <>
          "environment is not sent to it. Name a stored secret for that destination instead."
      end)

      Keyword.drop(config, present)
    else
      _same_or_not_overridden -> config
    end
  end

  defp deployment_url(url_key),
    do: :ixway |> Application.get_env(@config_key, []) |> Keyword.get(url_key)

  defp same_url(url) when is_binary(url), do: String.trim_trailing(url, "/")
  defp same_url(_url), do: nil

  # `config/0` runs many times per job; say it once per distinct destination.
  defp warn_once(marker, message) do
    marker = {__MODULE__, :warned, marker}

    if :persistent_term.get(marker, nil) == nil do
      :persistent_term.put(marker, true)
      Logger.warning(message.())
    end
  end

  @doc "One config value, nil when unset."
  @spec config(key :: atom()) :: term()
  def config(key), do: Keyword.get(config(), key)

  @doc """
  Another ixway gateway labeling is sent to (`extract.gateway_url`), without
  a trailing slash, or nil for this node (ADR-0274).
  """
  @spec remote_gateway_url() :: String.t() | nil
  def remote_gateway_url do
    case config(:remote_gateway_url) do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _unset -> nil
    end
  end

  defp put_layered(config, config_key, setting_key, transform) do
    case Settings.resolve(setting_key) do
      {:ok, %{source: source, value: value}} when source in [:environment, :store] ->
        Keyword.put(config, config_key, transform.(value))

      _default_or_unknown ->
        config
    end
  end

  defp backend(nil), do: nil
  defp backend("off"), do: :off
  defp backend("openai"), do: :openai
  defp backend("anthropic"), do: :anthropic
  defp backend("self"), do: :self
  defp backend("ladder"), do: :ladder
  defp backend(value) when is_atom(value), do: value

  # A vault secret named in settings replaces the deployment's key, and is
  # never sent over plain http to a host other than this machine. One that no
  # longer resolves removes the key rather than falling back to another.
  defp put_secret(config, config_key, setting_key, url_key) do
    case Settings.value!(setting_key) do
      name when is_binary(name) and name != "" ->
        url = Keyword.get(config, url_key)

        case vault_key(name, url) do
          {:ok, value} -> Keyword.put(config, config_key, value)
          {:refused, reason} -> refuse(config, config_key, {reason, setting_key, name, url})
        end

      _unset ->
        config
    end
  end

  defp refuse(config, config_key, {reason, setting_key, name, _url} = marker) do
    warn_once(marker, fn -> refusal(reason, setting_key, name) end)
    Keyword.delete(config, config_key)
  end

  defp vault_key(name, url) do
    case Secrets.fetch_destination(name, "provider") do
      {:ok, value} ->
        if CredentialDestination.insecure?(url, true),
          do: {:refused, :insecure},
          else: {:ok, value}

      :error ->
        {:refused, :purpose}
    end
  end

  defp refusal(:purpose, setting_key, name),
    do: "ixway: #{setting_key} #{name} is not a stored provider credential; no key is sent"

  defp refusal(:insecure, setting_key, name),
    do:
      "ixway: the endpoint for #{setting_key} uses plain http; the stored secret #{name} is " <>
        "not sent. Use https:// or remove the credential."

  @doc "Maps native Lemieux provider failures to the extraction worker's retry vocabulary."
  @spec inference_error(term()) :: {:error, term()}
  def inference_error(%{reason: reason}) do
    case Error.http_status(reason) do
      429 ->
        {:error, {:rate_limited, div(Error.retry_after_ms(reason) || 30_000, 1_000)}}

      status when is_integer(status) ->
        {:error, {:status, status}}

      _ ->
        {:error, transport_reason(reason)}
    end
  end

  def inference_error(reason), do: {:error, transport_reason(reason)}

  defp transport_reason(%Req.TransportError{} = reason), do: reason

  defp transport_reason(%Finch.TransportError{reason: reason}),
    do: %Req.TransportError{reason: reason}

  defp transport_reason(%Mint.TransportError{reason: reason}),
    do: %Req.TransportError{reason: reason}

  defp transport_reason({:http_streaming_failed, reason}), do: transport_reason(reason)

  defp transport_reason(%{cause: cause} = reason) when not is_nil(cause) do
    case transport_reason(cause) do
      %Req.TransportError{} = transport -> transport
      _ -> reason
    end
  end

  defp transport_reason(%ReqLLM.Error.API.Timeout{}), do: %Req.TransportError{reason: :timeout}
  defp transport_reason(:timeout), do: %Req.TransportError{reason: :timeout}
  defp transport_reason(reason), do: reason
end
