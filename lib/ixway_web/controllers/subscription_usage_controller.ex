defmodule IxwayWeb.SubscriptionUsageController do
  @moduledoc "Private subscription usage snapshots for authenticated gateway keys."

  use IxwayWeb, :controller

  alias Ixway.Gateway.KeyCache
  alias Ixway.Subscriptions.Usage
  alias IxwayWeb.ErrorEnvelope

  @doc "Returns the current key's private usage snapshot after rechecking its authorization."
  @spec index(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def index(conn, _) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    key = conn.assigns.gateway_key

    with {:ok, body} <- Usage.snapshot(key),
         {:ok, ^key} <- KeyCache.authenticate_hash(key.key_hash) do
      json(conn, body)
    else
      _ ->
        ErrorEnvelope.reply(
          conn,
          :unavailable,
          "Subscription usage is unavailable or its authority changed. Retry shortly."
        )
    end
  end
end
