defmodule Ixway.Gateway.ClaudeSubscriptionRelay do
  @moduledoc """
  The owner-configured Anthropic Messages relay for a Claude Code native sign-in.

  The dedicated endpoint has a fixed backend and an exact model allowlist.
  Neither the backend nor the endpoint is a candidate in the routing topology.
  """

  alias Ixway.Dialect.Anthropic
  alias Ixway.Egress.{HopHeaders, Request}
  alias Ixway.Gateway.{Backend, Key, PassthroughBasis, ProfileAccess, RoutingDecision}
  alias Ixway.ManagedAuthority

  @backend %Backend{
    id: "claude-subscription-relay",
    provider: :anthropic,
    dialect: :anthropic,
    base_url: "https://api.anthropic.com",
    engine: :cloud,
    location: :cloud,
    auth: :client_passthrough,
    supports_count_tokens: true
  }

  @client_headers ~w(accept content-type user-agent x-app x-client-request-id)

  @doc "Resolve the exact native model and check the key's current authority."
  @spec authorize(Key.t(), String.t()) ::
          :ok | {:error, :relay_disabled | :relay_model | :relay_scope}
  def authorize(%Key{} = key, model) do
    case if(ManagedAuthority.managed?(), do: [], else: config()[:models]) do
      [_ | _] = models ->
        cond do
          model not in models or not String.starts_with?(model, "claude-") ->
            {:error, :relay_model}

          not allowed?(key, model) ->
            {:error, :relay_scope}

          true ->
            :ok
        end

      _ ->
        {:error, :relay_disabled}
    end
  end

  defp allowed?(%Key{status: "active", role: nil, default_intent: nil} = key, model) do
    ProfileAccess.authorize(key, %{intent: nil}) == :ok and
      (is_nil(key.allowed_models) or MapSet.member?(key.allowed_models, {@backend.id, model}))
  end

  defp allowed?(_key, _model), do: false

  @doc "Whether this request may retain raw captures under the normal key and global policy."
  @spec capture_key(Key.t()) :: Key.t()
  def capture_key(key) do
    %{key | raw_capture: key.raw_capture and config()[:raw_capture] == true}
  end

  @doc "Build the only possible upstream request for this endpoint."
  @spec request(
          Plug.Conn.t(),
          :chat | :count_tokens,
          String.t(),
          binary(),
          boolean(),
          binary() | nil
        ) ::
          {:ok, Request.t(), RoutingDecision.t()} | {:error, :relay_credential | :relay_query}
  def request(conn, kind, model, raw_body, stream?, credential) do
    headers = HopHeaders.strip_connection_fields(conn.req_headers)

    with {:ok, auth} <- credential(credential, headers),
         {:ok, query} <- query(conn.query_string) do
      headers = forwarded_headers(headers) ++ [auth, {"accept-encoding", "identity"}]
      target = %{backend: @backend.id, model: model}

      decision = %RoutingDecision{
        decision_id: Ecto.UUID.generate(),
        requested_model: model,
        resolved_via: :explicit,
        reason: :claude_subscription_relay,
        candidates: [target],
        selected: target,
        feature_values: PassthroughBasis.evidence(@backend, [auth]),
        candidate_states: [
          %{"backend" => @backend.id, "model" => model, "provider" => "anthropic"}
        ]
      }

      request = %Request{
        method: "POST",
        url: @backend.base_url <> Anthropic.upstream_path(kind) <> query,
        headers: headers,
        body: raw_body,
        backend: @backend,
        ingress_dialect: :anthropic,
        target_model: model,
        kind: kind,
        stream: stream?
      }

      {:ok, request, decision}
    end
  end

  defp credential(value, headers) do
    # An Authorization field nominated by Connection was removed above.
    with true <- is_binary(value),
         [_] <- for({"authorization", value} <- headers, do: value) do
      {:ok, {"authorization", value}}
    else
      _ -> {:error, :relay_credential}
    end
  end

  defp query(""), do: {:ok, ""}
  defp query("beta=true"), do: {:ok, "?beta=true"}
  defp query(_), do: {:error, :relay_query}

  defp forwarded_headers(headers) do
    Enum.filter(headers, fn {name, _} ->
      name in @client_headers or
        String.starts_with?(name, ["anthropic-", "x-claude-code-", "x-stainless-"])
    end)
  end

  defp config, do: Application.get_env(:ixway, __MODULE__, [])
end
