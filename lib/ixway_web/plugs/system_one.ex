defmodule IxwayWeb.Plugs.SystemOne do
  alias Ixway.Gateway.Admission
  alias Ixway.Gateway.CaptureContext
  alias IxwayWeb.Plugs.GatewayKeyAuth
  alias IxwayWeb.Plugs.SensitiveErrorBoundary
  @moduledoc "The explicit unary System One gateway lane, before the chat gateway and parsers."
  @behaviour Plug
  import Plug.Conn
  alias Ixway.Gateway.{Budget, Refusal}
  alias Ixway.SystemOne.Inference
  alias IxwayWeb.{EconomicsErrors, EconomicsToken, ErrorEnvelope, MachineApi}
  @impl true
  def init(opts), do: opts
  @impl true
  def call(conn, _) do
    if conn.method == "POST" and MachineApi.normalize_path(conn.request_path) == "/systemone" do
      SensitiveErrorBoundary.protect(conn, :gateway, fn -> serve(conn) end)
    else
      conn
    end
  end

  defp serve(conn) do
    conn = GatewayKeyAuth.call(conn, [])

    if conn.halted do
      conn
    else
      case Admission.enter() do
        :ok ->
          started = System.monotonic_time()

          try do
            admitted(conn)
          after
            Ixway.Metrics.observe(
              "ixway_system_one_api_seconds",
              [stage: "total"],
              System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond) /
                1_000_000
            )

            Admission.leave()
          end

        {:shed, reason} ->
          conn |> put_resp_header("retry-after", "1") |> refuse(reason)
      end
    end
  end

  defp admitted(conn) do
    id = Ecto.UUID.generate()
    key = conn.assigns.gateway_key

    conn =
      conn |> put_resp_header("x-ixway-request-id", id) |> EconomicsToken.put_receipt(key.id, id)

    SensitiveErrorBoundary.with_conn(conn, fn -> read_and_handle(conn, key, id) end)
  end

  defp read_and_handle(conn, key, id) do
    case read(conn) do
      {:ok, raw, advanced} ->
        handle_body(advanced, key, id, raw)

      {:more, _, advanced} ->
        SensitiveErrorBoundary.with_conn(advanced, fn -> failure(advanced, :body_too_large) end)

      {:error, reason} ->
        failure(conn, reason)
    end
  end

  defp handle_body(conn, key, id, raw) do
    SensitiveErrorBoundary.with_conn(conn, fn -> plan_and_reply(conn, key, id, raw) end)
  end

  defp plan_and_reply(conn, key, id, raw) do
    with true <- key.status != "qualified",
         {:ok, body} <- decode(raw),
         {:ok, plan} <- Inference.preview(key, body),
         true <- local_allowed?(conn, plan.profile),
         {:ok, decision} <- EconomicsToken.apply_quote(conn, key, body, plan.decision, false),
         {:ok, response} <-
           Inference.execute(key, body, %{plan | decision: decision}, id, capture(conn, key)) do
      conn
      |> put_resp_header("x-ixway-resolved-model", response["model"])
      |> put_resp_header("x-ixway-resolved-backend", decision.selected.backend)
      |> reply(200, response)
    else
      {:error, :budget_exhausted} -> budget_failure(conn, key)
      {:error, reason} -> failure(conn, reason)
      _ -> failure(conn, :invalid_request)
    end
  end

  # A spent budget is the dialect routes' answer in this lane's envelope:
  # a 429 whose `retry-after` is the time to the window's reset, never the
  # one-second hint a transient 429 gets, and `x-should-retry: false` (see
  # `IxwayWeb.Plugs.Gateway`'s budget refusal).
  defp budget_failure(conn, key) do
    resets_at = Budget.window_end(key.budget_window, DateTime.utc_now())

    conn
    |> put_resp_header("x-ixway-budget-reset", DateTime.to_iso8601(resets_at))
    |> put_resp_header(
      "retry-after",
      Integer.to_string(Refusal.budget_retry_after(resets_at))
    )
    |> put_resp_header("x-should-retry", "false")
    |> refuse(:budget_exhausted)
  end

  # A body that cannot be read, or is not a JSON object, is
  # `malformed_request` (400); one that is an object `Inference` refuses is
  # `invalid_request` (422). A partial read keeps the connection it returned,
  # so the refusal is sent on it.
  defp read(conn) do
    case read_body(conn, length: 131_072, read_length: 131_072, read_timeout: 5_000) do
      {:error, _transport} -> {:error, :malformed_request}
      read -> read
    end
  end

  defp decode(raw) do
    case Jason.decode(raw) do
      {:ok, body} when is_map(body) -> {:ok, body}
      _not_an_object -> {:error, :malformed_request}
    end
  end

  defp capture(conn, key) do
    session = List.first(get_req_header(conn, "x-ixway-session-id"))

    CaptureContext.build(conn, key, %{
      source: if(session, do: "client_header", else: "generated"),
      id: if(is_binary(session), do: String.slice(session, 0, 256), else: Ecto.UUID.generate())
    })
  end

  defp local_allowed?(conn, p),
    do:
      get_req_header(conn, "x-ixway-residency") not in [["local_only"], ["local"]] or
        p["residency"] == "local"

  defp failure(conn, {:rate_limited, _key, _dimension, retry_after}) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> refuse(
      :rate_limit_error,
      "This key or System One profile is over its requests-per-minute limit. Retry in " <>
        "#{retry_after} seconds."
    )
  end

  defp failure(conn, {:gateway_cut, reason}) do
    {status, type, message} = Inference.cancellation(reason)
    conn = if status == 503, do: put_resp_header(conn, "retry-after", "1"), else: conn
    refuse(conn, type, message)
  end

  # The planner's reason is the type when it is a published one, and the
  # status is the type's (`IxwayWeb.ErrorEnvelope.status/1`). Every status a
  # retry can clear carries `retry-after`.
  defp failure(conn, reason) do
    type = ErrorEnvelope.known_type(reason, :invalid_request)

    conn =
      if ErrorEnvelope.status(type) in [429, 502, 503],
        do: put_resp_header(conn, "retry-after", "1"),
        else: conn

    refuse(conn, type)
  end

  # ixway's own envelope (ADR-0136): `/v1/systemone` is ixway's typed
  # inference lane, not a provider dialect. The planner's reason is the type,
  # as it always was. Shedding answers 503 here rather than the 529 the
  # dialect routes send: 529 is Anthropic's overloaded status, and this lane
  # speaks no vendor's dialect.
  defp refuse(conn, type, message \\ nil) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> ErrorEnvelope.reply(type, message || refusal_message(type))
    |> halt()
  end

  defp refusal_message(:invalid_request),
    do:
      "Send a JSON object with only model, state and questions, as the System One contract " <>
        "describes."

  defp refusal_message(:malformed_request),
    do:
      "The request body could not be read as a JSON object. Send one with model, state and " <>
        "questions, as the System One contract describes."

  defp refusal_message(type), do: EconomicsErrors.message(type)

  defp reply(conn, status, body),
    do:
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "private, no-store")
      |> send_resp(status, Jason.encode!(body))
      |> halt()
end
