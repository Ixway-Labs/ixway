defmodule IxwayWeb.RoutingFeedbackController do
  @moduledoc """
  `POST /v1/ixway/feedback` — an outcome against a routing decision
  (ADR-0085 decision 5).

  `202` because nothing is resolved at write time: the decision this names
  may not have settled yet, and the match happens when
  `mix ixway.routing.eval` reads. `200` on a recognised idempotency key,
  `422` naming every field that failed. Feedback has a separate per-key
  request-per-minute counter and is capped even when the key's model traffic
  is otherwise unlimited; an exhausted feedback bucket receives JSON `429` with
  `Retry-After` before any durable write.

  `not_found/2` is the other half of the carve-out, and it is why this
  controller exists rather than a bare route. `/v1/ixway/` is the first `/v1`
  path `IxwayWeb.Plugs.Gateway` hands to the router (ADR-0085 decision 6), so
  an unmatched path under it would otherwise reach Phoenix's HTML error page
  — the exact failure the plug's blanket claim exists to prevent: a
  client on a hand-typed base URL parses every answer as JSON.

  Every refusal here is ixway's error envelope (`IxwayWeb.ErrorEnvelope`,
  ADR-0136), because `/v1/ixway/` is ixway's own surface rather than a
  provider dialect. The not-found used to borrow Anthropic's shape and its
  `not_found_error` type; it is now `not_found`, the type the receipt lookup
  under the same prefix already answered with.
  """

  use IxwayWeb, :controller

  alias Ixway.Gateway.RateLimit
  alias Ixway.Observe.RoutingFeedback
  alias IxwayWeb.ErrorEnvelope

  # Feedback is a small control-plane write, never a license for an otherwise
  # unlimited model key to grow this table without admission.
  @feedback_rpm_limit 60

  @doc "Records a bounded, idempotent outcome for a routing decision."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, params) do
    key = conn.assigns.gateway_key

    case RateLimit.check_and_admit(feedback_key(key)) do
      :ok -> record(conn, key, params)
      {:error, {:rate_limited, _key, :rpm, retry_after}} -> rate_limited(conn, retry_after)
      {:error, _other} -> rate_limited(conn, RateLimit.retry_after(DateTime.utc_now()))
    end
  end

  defp record(conn, key, params) do
    case RoutingFeedback.record(key, params) do
      {:ok, :created} ->
        conn |> put_status(:accepted) |> json(%{data: %{status: "recorded"}})

      {:ok, :duplicate} ->
        json(conn, %{data: %{status: "duplicate"}})

      {:error, fields} ->
        ErrorEnvelope.invalid(conn, fields)
    end
  end

  defp feedback_key(key) do
    rpm_limit = min(key.rpm_limit || @feedback_rpm_limit, @feedback_rpm_limit)
    %{key | id: key.id <> ":feedback", rpm_limit: rpm_limit, tpm_limit: nil}
  end

  defp rate_limited(conn, retry_after) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after))
    |> ErrorEnvelope.reply(
      :rate_limit_error,
      "This key has reached its feedback limit for this minute (#{@feedback_rpm_limit} " <>
        "reports, or the key's lower request limit). Nothing was recorded; retry in " <>
        "#{retry_after} seconds."
    )
  end

  @doc "Returns a JSON error for unrecognized paths in the gateway's own API namespace."
  @spec not_found(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def not_found(conn, _params) do
    ErrorEnvelope.reply(
      conn,
      :not_found,
      "Nothing is served at #{conn.method} #{conn.request_path}. Check the path against the " <>
        "API reference."
    )
  end
end
