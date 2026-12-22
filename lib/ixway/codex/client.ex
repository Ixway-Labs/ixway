defmodule Ixway.Codex.Client do
  @moduledoc "Off-path Codex refresh and usage calls. Fixed origins, no redirects/retries, bounded bodies and sanitized errors."

  @client_version_cache {__MODULE__, :client_version}
  @client_version_ttl 6 * 60 * 60
  @fallback_client_version "0.156.1"

  @doc "Exchanges a refresh token at the fixed authorization endpoint in a single attempt."
  @spec refresh(map(), keyword()) :: {:ok, map()} | {:error, map()}
  def refresh(tokens, opts \\ []) do
    request(:post, "https://auth.openai.com/oauth/token",
      opts: opts,
      operation: "refresh",
      form: [
        grant_type: "refresh_token",
        refresh_token: tokens["refresh_token"],
        client_id: "app_EMoamEEZ73f0CkXaXp7hrann"
      ]
    )
  end

  @doc "Fetches current usage for the selected account using its access token."
  @spec usage(map(), String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def usage(tokens, account_id, opts \\ []) do
    account_get("usage", "usage", tokens, account_id, opts)
  end

  @doc "Read the provider's banked reset details for the authenticated account."
  @spec reset_credits(map(), String.t(), keyword()) :: {:ok, map()} | {:error, map()}
  def reset_credits(tokens, account_id, opts \\ []) do
    opts =
      Keyword.merge(
        [connect_options: [timeout: 2_000], receive_timeout: 2_000, request_timeout: 4_000],
        opts
      )

    account_get("rate-limit-reset-credits", "reset_credits", tokens, account_id, opts)
  end

  @doc "Redeem the selected banked reset with the committed request identifier."
  @spec consume_reset(map(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, map()}
  def consume_reset(tokens, account_id, credit_id, request_id, opts \\ []) do
    request(:post, "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume",
      opts:
        Keyword.merge(
          [connect_options: [timeout: 2_000], receive_timeout: 2_000, request_timeout: 4_000],
          opts
        ),
      operation: "consume_reset",
      headers: account_headers(tokens, account_id),
      json: %{"redeem_request_id" => request_id, "credit_id" => credit_id}
    )
  end

  defp account_get(path, operation, tokens, account_id, opts) do
    request(:get, "https://chatgpt.com/backend-api/wham/" <> path,
      opts: opts,
      operation: operation,
      headers: account_headers(tokens, account_id)
    )
  end

  defp account_headers(tokens, account_id) do
    [
      {"authorization", "Bearer " <> tokens["access_token"]},
      {"chatgpt-account-id", account_id}
    ]
  end

  @doc "Visible Codex API model IDs for this account, discovered off the request path."
  @spec models(map(), String.t(), keyword()) :: {:ok, [String.t()]} | {:error, map() | atom()}
  def models(tokens, account_id, opts \\ []) do
    {version, opts} = Keyword.pop(opts, :client_version, nil)

    with {:ok, %{"models" => models}} when is_list(models) <-
           request(:get, "https://chatgpt.com/backend-api/codex/models",
             opts: opts,
             operation: "models",
             params: [client_version: version || client_version()],
             headers: [
               {"authorization", "Bearer " <> tokens["access_token"]},
               {"chatgpt-account-id", account_id},
               {"originator", "ixway"}
             ]
           ),
         true <- length(models) <= 256 and Enum.all?(models, &is_map/1) do
      {:ok,
       models
       |> Enum.filter(&(&1["visibility"] == "list" and &1["supported_in_api"] == true))
       |> Enum.map(& &1["slug"])
       |> Enum.filter(&valid_model_id?/1)
       |> Enum.uniq()
       |> Enum.sort()}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_response}
    end
  end

  # Codex's model service varies its list by client version. The latest
  # stable CLI release is a public, provider-owned source for that version;
  # cache it per node so minute account polls do not hammer GitHub. A failed
  # version lookup leaves the last known version in use until the next poll.
  defp client_version do
    now = System.system_time(:second)

    case :persistent_term.get(@client_version_cache, nil) do
      {version, checked_at} when checked_at + @client_version_ttl > now ->
        version

      previous ->
        version = latest_client_version() || previous_version(previous)
        :persistent_term.put(@client_version_cache, {version, now})
        version
    end
  end

  defp latest_client_version do
    case request(:get, "https://api.github.com/repos/openai/codex/releases/latest",
           headers: [{"user-agent", "ixway-codex-model-discovery"}]
         ) do
      {:ok, %{"tag_name" => "rust-v" <> version}} ->
        if Regex.match?(~r/^\d+\.\d+\.\d+$/, version), do: version

      _ ->
        nil
    end
  end

  defp previous_version({version, _}) when is_binary(version), do: version
  defp previous_version(_), do: @fallback_client_version

  defp valid_model_id?(value),
    do: is_binary(value) and byte_size(value) in 1..128 and not String.contains?(value, "*")

  defp request(method, url, options) do
    {overrides, options} = Keyword.pop(options, :opts, [])
    {operation, options} = Keyword.pop(options, :operation, "discovery")

    opts =
      [
        method: method,
        url: url,
        retry: false,
        redirect: false,
        receive_timeout: 10_000,
        connect_options: [timeout: 5_000],
        request_timeout: 15_000,
        into: &collect/2,
        decode_body: false
      ] ++ options

    case Req.request(Keyword.merge(opts, overrides)) do
      {:ok, %{private: %{codex_overflow: true}}} ->
        failure(operation, "response_too_large")

      {:ok, %{status: 200, body: body}} ->
        case body |> IO.iodata_to_binary() |> Jason.decode() do
          {:ok, value} when is_map(value) -> {:ok, value}
          _ -> failure(operation, "invalid_response")
        end

      {:ok, response} ->
        response_failure(operation, response)

      {:error, %Req.TransportError{reason: reason}}
      when reason in [:econnrefused, :nxdomain, :enetunreach, :ehostunreach] ->
        failure(operation, "connection_not_established", "retryable")

      _ ->
        failure(operation, "upstream_unavailable")
    end
  rescue
    _ -> failure(Keyword.get(options, :operation, "discovery"), "upstream_unavailable")
  end

  @terminal_codes ~w(invalid_grant invalid_refresh_token token_expired refresh_token_expired refresh_token_invalidated refresh_token_reused)
  @known_codes @terminal_codes ++
                 ~w(invalid_client invalid_scope unauthorized_client access_denied server_error temporarily_unavailable)

  defp response_failure(operation, response) do
    code = error_code(response.body)

    recovery =
      cond do
        operation == "refresh" and code in @terminal_codes ->
          "reauth_required"

        code in ~w(invalid_client invalid_scope unauthorized_client access_denied) ->
          "configuration"

        code in ~w(server_error temporarily_unavailable) ->
          "retryable"

        operation != "refresh" ->
          "retryable"

        true ->
          "ambiguous"
      end

    {:error,
     %{
       "operation" => operation,
       "code" => code,
       "status" => response.status,
       "recovery" => recovery
     }}
  end

  defp error_code(body) do
    case body |> IO.iodata_to_binary() |> Jason.decode() do
      {:ok, document} ->
        code =
          case document do
            %{"error" => %{"code" => code}} -> code
            %{"error" => code} when is_binary(code) -> code
            _ -> nil
          end

        if code in @known_codes, do: code, else: "provider_error"

      _ ->
        "provider_error"
    end
  end

  defp failure(operation, code, recovery \\ nil) do
    {:error,
     %{
       "operation" => operation,
       "code" => code,
       "recovery" => recovery || if(operation == "refresh", do: "ambiguous", else: "retryable")
     }}
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :codex_bytes, 0) + byte_size(bytes)

    if size > 1_048_576 do
      {:halt, {request, Req.Response.put_private(response, :codex_overflow, true)}}
    else
      response =
        response
        |> Req.Response.put_private(:codex_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])

      {:cont, {request, response}}
    end
  end
end
