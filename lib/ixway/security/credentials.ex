defmodule Ixway.Security.Credentials do
  @moduledoc """
  Credential-name and value redaction shared by HTTP errors, telemetry, and
  durable raw capture.

  Header names are deliberately broader than the gateway's current auth
  implementations. Provider-specific headers configured under ReqLLM HTTP
  options are treated as credentials too, so adding a provider cannot silently
  widen the exception or capture disclosure surface.
  """

  @fixed_headers MapSet.new(~w(
    authorization proxy-authorization cookie set-cookie
    x-api-key x-goog-api-key api-key xi-api-key
    x-ixway-key x-ixway-telemetry-key x-ixway-internal-token
    x-csrf-token x-session-token
    cf-access-client-secret cf-access-jwt-assertion
    x-amz-security-token x-goog-iap-jwt-assertion
  ))

  @type headers :: [{String.t(), String.t()}]

  @doc "Whether a header is fixed-sensitive or configured as a provider header."
  @spec sensitive_header?(name :: String.t()) :: boolean()
  def sensitive_header?(name) when is_binary(name) do
    normalized = String.downcase(name)
    MapSet.member?(@fixed_headers, normalized) or normalized in configured_header_names()
  end

  @doc "Redacts sensitive header values with a caller-supplied representation."
  @spec redact_headers(headers(), (String.t() -> String.t())) :: headers()
  def redact_headers(headers, redactor) when is_list(headers) and is_function(redactor, 1) do
    Enum.map(headers, fn {name, value} ->
      normalized = String.downcase(name)
      value = if sensitive_header?(normalized), do: redactor.(value), else: value
      {normalized, value}
    end)
  end

  @doc "Known request and configured provider credential values, never for display."
  @spec all_secret_values(headers()) :: [String.t()]
  def all_secret_values(headers \\ []) when is_list(headers) do
    request_values =
      for {name, value} <- headers,
          is_binary(value),
          sensitive_header?(name),
          do: value

    (request_values ++ configured_secret_values())
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 4))
    |> Enum.uniq()
  end

  @doc "Replaces exact known credentials and recognizable inline auth forms."
  @spec redact_text(value :: String.t(), secrets :: [String.t()]) :: String.t()
  def redact_text(value, secrets \\ configured_secret_values()) when is_binary(value) do
    value
    |> redact_exact(secrets)
    # The length floor is load-bearing, not tidiness. Unbounded, this rewrote
    # the English phrase "bearer token" wherever it appeared in prose — and on
    # a coding-agent plane that is constantly, in documentation and in the
    # model's own replies. Two things went wrong with that. The redacted text
    # is what we store, so ordinary content was corrupted; and settlement
    # hashes what it stores, so a sentence about bearer tokens changed a
    # block's identity. Real bearer credentials are long (JWTs, `sk-` keys);
    # English words after "bearer" are not.
    |> then(&Regex.replace(~r/(?i)(\bbearer\s+)[a-z0-9._~+\/=:-]{16,}/, &1, "\\1[REDACTED]"))
    |> then(
      &Regex.replace(
        ~r/(?i)((?:x-api-key|x-goog-api-key|api-key|xi-api-key|x-ixway-key|x-ixway-telemetry-key|authorization)\s*[:=]\s*)[^\s,;]+/,
        &1,
        "\\1[REDACTED]"
      )
    )
    |> then(
      &Regex.replace(
        ~r/\b(?:ix[kt]_[a-zA-Z0-9._-]{8,}|ixa_[a-zA-Z0-9_-]{43})\b/,
        &1,
        "[REDACTED]"
      )
    )
  end

  @doc "Recursively redacts credential values inside structured error or telemetry data."
  @spec redact_term(term(), secrets :: [String.t()]) :: term()
  def redact_term(term, secrets \\ configured_secret_values())

  def redact_term(value, secrets) when is_binary(value), do: redact_text(value, secrets)

  def redact_term(value, secrets) when is_list(value),
    do: Enum.map(value, &redact_term(&1, secrets))

  # Structural runtime values inside normalized telemetry (DateTime, Decimal,
  # URI, and similar) are not user-authored error text and must retain their
  # protocol-bearing representation.
  def redact_term(%module{} = value, _secrets) when is_atom(module), do: value

  def redact_term(%{} = value, secrets) do
    Map.new(value, fn {key, nested} -> {key, redact_term(nested, secrets)} end)
  end

  def redact_term(value, secrets) when is_tuple(value) do
    value |> Tuple.to_list() |> Enum.map(&redact_term(&1, secrets)) |> List.to_tuple()
  end

  def redact_term(value, _secrets), do: value

  defp redact_exact(value, secrets) do
    Enum.reduce(secrets, value, fn
      secret, redacted when is_binary(secret) and byte_size(secret) >= 4 ->
        String.replace(redacted, secret, "[REDACTED]")

      _invalid, redacted ->
        redacted
    end)
  end

  defp configured_header_names do
    gateway_backends()
    |> Enum.flat_map(&header_names(Map.get(&1, :provider_options, [])))
    |> Enum.map(&String.downcase/1)
    |> Enum.uniq()
  end

  defp header_names(%{} = value), do: value |> Map.to_list() |> header_names()

  defp header_names(values) when is_list(values) do
    Enum.flat_map(values, fn
      {key, headers} when key in [:headers, "headers"] and is_list(headers) ->
        Enum.flat_map(headers, fn
          {name, _value} when is_binary(name) -> [name]
          _invalid -> []
        end)

      {_key, nested} ->
        header_names(nested)

      nested ->
        header_names(nested)
    end)
  end

  defp header_names(value) when is_tuple(value), do: value |> Tuple.to_list() |> header_names()
  defp header_names(_value), do: []

  defp configured_secret_values do
    gateway_backends()
    |> Enum.flat_map(fn backend ->
      auth_values(Map.get(backend, :auth)) ++
        credential_values(Map.get(backend, :credentials, [])) ++
        environment_values(Map.get(backend, :provider_options, [])) ++
        configured_header_values(Map.get(backend, :provider_options, []))
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp gateway_backends do
    :ixway
    |> Application.get_env(Ixway.Gateway, [])
    |> Keyword.get(:backends, [])
    |> Enum.filter(&is_map/1)
  end

  defp credential_values(credentials) when is_list(credentials) do
    Enum.flat_map(credentials, fn
      %{} = credential -> auth_values(Map.get(credential, :auth))
      _invalid -> []
    end)
  end

  defp credential_values(_invalid), do: []

  defp auth_values({kind, {:env, variable}})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key],
       do: environment_value(variable)

  defp auth_values({kind, value})
       when kind in [:api_key, :bearer, :google_api_key, :azure_api_key, :elevenlabs_api_key] and
              is_binary(value),
       do: [value]

  defp auth_values(_other), do: []

  defp environment_values({:env, variable}) when is_binary(variable),
    do: environment_value(variable)

  defp environment_values(%{} = value),
    do: value |> Map.values() |> Enum.flat_map(&environment_values/1)

  defp environment_values(value) when is_list(value),
    do: Enum.flat_map(value, &environment_values/1)

  defp environment_values(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.flat_map(&environment_values/1)

  defp environment_values(_value), do: []

  defp environment_value(variable) do
    case System.get_env(variable) do
      value when is_binary(value) and value != "" -> [value]
      _missing -> []
    end
  end

  defp configured_header_values(%{} = value),
    do: value |> Map.to_list() |> configured_header_values()

  defp configured_header_values(values) when is_list(values) do
    Enum.flat_map(values, fn
      {key, headers} when key in [:headers, "headers"] and is_list(headers) ->
        Enum.flat_map(headers, fn
          {_name, {:env, variable}} when is_binary(variable) -> environment_value(variable)
          {_name, value} when is_binary(value) -> [value]
          _invalid -> []
        end)

      {_key, nested} ->
        configured_header_values(nested)

      nested ->
        configured_header_values(nested)
    end)
  end

  defp configured_header_values(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> configured_header_values()

  defp configured_header_values(_value), do: []
end
