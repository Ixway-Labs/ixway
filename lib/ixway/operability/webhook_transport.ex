defmodule Ixway.Operability.WebhookTransport do
  @moduledoc "Posts a signed delivery or synthetic probe to a configured threshold receiver."
  alias Ixway.Operability.WebhookEndpoint
  alias Ixway.Security.CredentialEnv
  require Logger

  @doc "Posts a delivery or probe using the configured receiver's signing policy."
  @spec post(WebhookEndpoint.t(), Ecto.UUID.t(), map(), keyword()) ::
          {:ok, pos_integer()} | {:error, :transport}
  def post(endpoint, event_id, payload, opts \\ []) do
    body = Jason.encode!(payload)

    headers =
      [{"content-type", "application/json"}, {"idempotency-key", event_id}] ++
        signature_headers(endpoint, body)

    options =
      Ixway.Outbound.status_options()
      |> Keyword.merge(opts)
      |> Keyword.merge(body: body, headers: headers, retry: false)

    case Req.post(endpoint.url, options) do
      {:ok, %{status: status}} -> {:ok, status}
      {:error, _reason} -> {:error, :transport}
    end
  end

  defp signature_headers(%WebhookEndpoint{secret_env: nil}, _body), do: []

  defp signature_headers(%WebhookEndpoint{secret_env: env} = endpoint, body) do
    case CredentialEnv.fetch(env) do
      {:ok, secret} ->
        timestamp = Integer.to_string(System.system_time(:second))
        timestamped = hmac(secret, timestamp <> "." <> body)

        [
          {"x-ixway-signature", "sha256=" <> hmac(secret, body)},
          {"x-ixway-signature-v2", "t=" <> timestamp <> ",sha256=" <> timestamped}
        ]

      _missing ->
        # Delivery continues unsigned, as before, but never silently: a
        # receiver that verifies will refuse it, and the operator must know why.
        Logger.warning(
          "Webhook endpoint #{inspect(endpoint.name)} names secret_env #{inspect(env)}, " <>
            "which does not resolve to a usable secret; this delivery is unsigned."
        )

        []
    end
  end

  defp hmac(secret, data),
    do: :crypto.mac(:hmac, :sha256, secret, data) |> Base.encode16(case: :lower)
end
