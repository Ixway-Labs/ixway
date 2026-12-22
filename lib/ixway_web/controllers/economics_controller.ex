defmodule IxwayWeb.EconomicsController do
  alias Ixway.Economics.Advice
  alias Ixway.Gateway.RateLimit
  alias Ixway.SystemOne.Inference
  @moduledoc "Authenticated request economics, discovery and reconciliation."
  use IxwayWeb, :controller
  alias Ixway.Economics.{Quotes, Receipts}
  alias IxwayWeb.{EconomicsErrors, EconomicsToken, ErrorEnvelope, Plugs.Gateway}

  plug :private_response

  defp private_response(conn, _), do: put_resp_header(conn, "cache-control", "private, no-store")

  @dialects %{"openai_chat" => :openai_chat, "anthropic" => :anthropic, "responses" => :responses}

  @max_body_bytes 524_288
  @max_headers 24
  @max_header_value_bytes 1024

  @doc "Estimates the economics of a proposed request for the authenticated key."
  @spec quote(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def quote(conn, %{"request" => %{} = body} = params) do
    key = conn.assigns.gateway_key

    with :ok <- limit(key),
         :ok <- within_size(params),
         {:ok, request_conn} <- request_conn(conn, params),
         {:ok, plan} <- preview(request_conn, key, body, params),
         {:ok, claims, result} <-
           Quotes.issue(
             key,
             body,
             EconomicsToken.binding_headers(request_conn),
             plan.decision,
             params
           ),
         :ok <- Quotes.cap(claims, params["max_cost_usd"]) do
      json(conn, %{data: Map.put(result, "token", EconomicsToken.sign(claims))})
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def quote(conn, _),
    do:
      error(
        conn,
        {:invalid_request, ~s(Send the request to quote as a JSON object under "request".)}
      )

  @doc "Looks up the key's recorded request receipt."
  @spec receipt(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def receipt(conn, %{"id" => id}) do
    key = conn.assigns.gateway_key

    case Receipts.fetch(key.id, id) do
      {:ok, receipt} ->
        json(conn, %{data: receipt})

      _ ->
        if EconomicsToken.pending_receipt?(
             List.first(get_req_header(conn, "x-ixway-receipt-token")),
             key.id,
             id
           ) do
          conn
          |> put_status(202)
          |> put_resp_header("retry-after", "1")
          |> json(%{
            data: %{
              request_id: id,
              state: "pending_or_unavailable",
              cost: %{state: "unknown", amount: nil}
            }
          })
        else
          error(conn, :not_found)
        end
    end
  end

  @doc "Lists models available to this key for economic comparison."
  @spec models(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def models(conn, _),
    do: json(conn, %{data: Inference.models(conn.assigns.gateway_key)})

  @doc "Returns routing advice for a validated request under the key's limits."
  @spec advice(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def advice(conn, params) do
    key = conn.assigns.gateway_key

    with :ok <- limit(key),
         {:ok, claims} <- EconomicsToken.verify(params["quote"]),
         true <-
           claims["key_id"] == key.id and claims["route_version"] == Quotes.route_version(key),
         {:ok, expiry, _} <- DateTime.from_iso8601(claims["expires_at"]),
         true <- DateTime.compare(DateTime.utc_now(), expiry) == :lt,
         {:ok, advice} <- Advice.evaluate(claims, params) do
      json(conn, %{data: advice})
    else
      {:error, reason} ->
        error(conn, reason)

      _ ->
        error(
          conn,
          {:invalid_request,
           "The quote has expired or was issued for another key or route; request a new quote."}
        )
    end
  end

  defp preview(_conn, key, body, %{"dialect" => "system_one"}),
    do: Inference.preview(key, body)

  defp preview(conn, key, body, _), do: Gateway.preview_request(conn, key, body)

  defp within_size(params) do
    if byte_size(Jason.encode!(params)) <= @max_body_bytes,
      do: :ok,
      else: {:error, {:payload_too_large, "The quote body is larger than 512 KiB."}}
  end

  defp request_conn(conn, params) do
    headers = params["headers"] || %{}
    dialect = params["dialect"] || "openai_chat"

    with :ok <- check_dialect(dialect),
         :ok <- check_headers(headers) do
      {:ok,
       %{conn | req_headers: Enum.to_list(headers)}
       |> put_private(:ixway_economics_dialect, @dialects[dialect])}
    end
  end

  defp check_dialect(dialect) when is_map_key(@dialects, dialect) or dialect == "system_one",
    do: :ok

  defp check_dialect(dialect) do
    {:error,
     {:invalid_request,
      "Unknown dialect #{quoted(dialect)}. Use openai_chat, anthropic, responses or system_one."}}
  end

  # What is refused is named, never echoed back whole: a header value can be
  # a credential a client pasted into the wrong field.
  defp check_headers(headers) when is_map(headers) and map_size(headers) > @max_headers,
    do: {:error, {:invalid_request, "Send at most #{@max_headers} routing headers with a quote."}}

  defp check_headers(headers) when is_map(headers) do
    case Enum.find(headers, &(not valid_header?(&1))) do
      nil ->
        :ok

      {name, value}
      when is_binary(name) and is_binary(value) and
             byte_size(value) > @max_header_value_bytes ->
        {:error,
         {:invalid_request,
          "Header #{quoted(name)} is longer than #{@max_header_value_bytes} bytes."}}

      {name, value} when is_binary(name) and is_binary(value) ->
        {:error,
         {:invalid_request, "Header #{quoted(name)} is not a routing header a quote can bind."}}

      {name, _value} ->
        {:error, {:invalid_request, "Header #{quoted(name)} must have a string value."}}
    end
  end

  defp check_headers(_headers),
    do: {:error, {:invalid_request, ~s("headers" must be an object of string values.)}}

  defp valid_header?({k, v}) do
    is_binary(k) and is_binary(v) and byte_size(v) <= @max_header_value_bytes and
      Quotes.scope_headers([{k, v}]) != []
  end

  defp quoted(value) when is_binary(value), do: ~s("#{String.slice(value, 0, 64)}")
  defp quoted(value), do: value |> Jason.encode!() |> String.slice(0, 64)

  defp limit(key),
    do:
      RateLimit.check_and_admit(%{
        key
        | id: key.id <> ":economics",
          rpm_limit: 60,
          tpm_limit: nil
      })

  # Every refusal is ixway's envelope (ADR-0136). `type` is what clients
  # branch on and never changes; `message` says what to do about it; the
  # status is the type's own (`IxwayWeb.ErrorEnvelope.status/1`).
  defp error(conn, {:rate_limited, _key, _dimension, retry_after}) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> ErrorEnvelope.reply(
      :rate_limit_error,
      "Route economics answers 60 requests a minute per key. Retry in #{retry_after} seconds."
    )
  end

  defp error(conn, {type, message})
       when type in [:invalid_request, :payload_too_large] and is_binary(message),
       do: ErrorEnvelope.reply(conn, type, message)

  # The planner's reason is the type when it is a published one. Internal
  # structs/errors, and a reason nobody published, are never part of this
  # public boundary.
  defp error(conn, reason) when is_atom(reason) and reason != :invalid_request do
    if ErrorEnvelope.known?(reason),
      do: ErrorEnvelope.reply(conn, reason, EconomicsErrors.message(reason)),
      else: error(conn, :invalid_request)
  end

  defp error(conn, _other),
    do: error(conn, {:invalid_request, "This request cannot be quoted."})
end
