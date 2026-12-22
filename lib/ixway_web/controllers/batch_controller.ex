defmodule IxwayWeb.BatchController do
  @moduledoc "Virtual-key-scoped asynchronous batch submission, results and cancellation."
  use IxwayWeb, :controller
  alias Ixway.Batches
  alias Ixway.Gateway.{Keys, RateLimit}
  alias Ixway.Security.Bearer
  alias IxwayWeb.ErrorEnvelope

  @doc "Accepts an asynchronous batch for the authenticated virtual key."
  @spec create(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def create(conn, params) do
    key = conn.assigns.gateway_key
    limited = %{key | id: key.id <> ":batches", rpm_limit: 10, tpm_limit: nil}

    case RateLimit.check_and_admit(limited) do
      :ok -> respond(conn, Batches.submit(key, token(conn, key), params), :accepted)
      _ -> respond(conn, {:error, :queue_full}, :accepted)
    end
  end

  @doc "Reports progress for a batch owned by the key."
  @spec show(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def show(conn, %{"id" => id}),
    do: respond(conn, Batches.fetch(conn.assigns.gateway_key.id, id), :ok)

  @doc "Requests cancellation of the key's batch."
  @spec cancel(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def cancel(conn, %{"id" => id}),
    do: respond(conn, Batches.cancel(conn.assigns.gateway_key.id, id), :ok)

  @doc "Reads one batch item by its client-supplied identifier."
  @spec result(conn :: Plug.Conn.t(), params :: map()) :: Plug.Conn.t()
  def result(conn, %{"id" => id, "custom_id" => custom_id}),
    do: respond(conn, Batches.result(conn.assigns.gateway_key.id, id, custom_id), :ok)

  defp token(conn, key) do
    tokens =
      get_req_header(conn, "x-ixway-key") ++
        get_req_header(conn, "x-api-key") ++
        Bearer.tokens(get_req_header(conn, "authorization"))

    Enum.find(tokens, fn value ->
      case Keys.authenticate(value) do
        {:ok, authenticated} -> authenticated.id == key.id
        _ -> false
      end
    end)
  end

  defp respond(conn, {:ok, data}, status), do: conn |> put_status(status) |> json(%{data: data})

  # ixway's own envelope (ADR-0136). The reason is the type, as it always
  # was, so `{:http, 429, "queue_full", "60"}` in the SDKs still matches, and
  # the status is the type's own (`IxwayWeb.ErrorEnvelope.status/1`).
  defp respond(conn, {:error, reason}, _status) do
    type = ErrorEnvelope.known_type(reason, :invalid_request)

    conn =
      if type == :queue_full, do: put_resp_header(conn, "retry-after", "60"), else: conn

    ErrorEnvelope.reply(conn, type, message(reason))
  end

  @messages %{
    not_found: "No batch or result with that id belongs to this key.",
    disabled:
      "This gateway does not accept a batch for the requested route. Check batch acceptance under Gateway › Routing › Advanced.",
    unauthorized:
      "The key that sent this batch could not be confirmed. Send an active ixway key.",
    idempotency_conflict:
      "This idempotency key was already used for a different batch. Resend the identical " <>
        "batch, or choose a new key.",
    queue_full:
      "This key already has as many batches waiting as it may, or is submitting too fast. " <>
        "Retry after the retry-after interval.",
    invalid_request:
      "The batch is invalid. Send an idempotency_key and 1 to 100 non-streaming requests, " <>
        "each with a unique custom_id, a supported path and a body naming a model.",
    native_batch_not_allowed:
      "Provider-native execution is not allowed for this key or target. Submit without " <>
        "execution to run the batch through the gateway."
  }

  defp message(type),
    do:
      Map.get(
        @messages,
        type,
        "The batch was refused. The error type names the reason; check the batch against the " <>
          "batches guide and send it again."
      )
end
