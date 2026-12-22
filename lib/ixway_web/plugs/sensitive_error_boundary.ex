defmodule IxwayWeb.Plugs.SensitiveErrorBoundary do
  @moduledoc """
  Sanitized exception boundary for credential-bearing machine APIs.

  Unexpected exceptions are logged without the connection, arguments, or raw
  reason term. Before any response byte is committed the caller receives a
  generic JSON 500 and HTTP/1 closes the connection; after a response begins,
  the boundary never appends or
  rewrites bytes.
  """

  import Plug.Conn

  require Logger

  alias Ixway.Security.{ClaudeSubscriptionCredential, Credentials}
  alias IxwayWeb.MachineApi
  alias Plug.Conn.WrapperError

  @type surface :: :gateway | :telemetry

  @doc "Runs a credential-bearing request inside the sanitized boundary."
  @spec protect(Plug.Conn.t(), surface(), (-> Plug.Conn.t())) :: Plug.Conn.t()
  def protect(%Plug.Conn{} = conn, surface, request) when is_function(request, 0) do
    request.()
  rescue
    error in WrapperError ->
      handle_failure(error.conn, surface, error.kind, error.reason, error.stack, conn.req_headers)

    exception ->
      handle_failure(conn, surface, :error, exception, __STACKTRACE__)
  catch
    kind, reason -> handle_failure(conn, surface, kind, reason, __STACKTRACE__)
  end

  @doc """
  Carries the current connection through an exceptional continuation.

  Call after a body read advances the connection, and around each subsequent
  read. Nested continuations retain the innermost connection. The outer
  `protect/3` boundary still owns sanitizing and sending the response.
  """
  @spec with_conn(Plug.Conn.t(), (-> result)) :: result when result: term()
  def with_conn(%Plug.Conn{} = conn, continuation) when is_function(continuation, 0) do
    continuation.()
  catch
    :error, %WrapperError{} = error ->
      WrapperError.reraise(error)

    kind, reason ->
      WrapperError.reraise(%WrapperError{
        conn: conn,
        kind: kind,
        reason: reason,
        stack: __STACKTRACE__
      })
  end

  defp handle_failure(conn, surface, kind, reason, stacktrace, original_headers \\ []) do
    headers = original_headers ++ conn.req_headers

    secrets = Credentials.all_secret_values(headers)

    detail = kind |> failure_detail(reason, secrets) |> ClaudeSubscriptionCredential.redact()
    Logger.error("ixway #{surface} request failed: #{detail} at #{top_frame(stacktrace)}")

    if response_started?() do
      conn
    else
      conn
      |> clear_sensitive_response_state()
      |> close_failed_http1()
      |> put_resp_content_type("application/json")
      |> send_resp(500, Jason.encode!(error_body(conn, surface)))
      |> halt()
    end
  end

  defp failure_detail(:error, reason, secrets) when is_exception(reason) do
    reason
    |> Exception.message()
    |> Credentials.redact_text(secrets)
  end

  defp failure_detail(kind, reason, secrets) do
    reason = reason |> Credentials.redact_term(secrets) |> inspect(limit: 5, printable_limit: 128)
    "#{kind}: #{reason}"
  end

  defp top_frame([{module, function, arity, location} | _rest]) when is_integer(arity),
    do: Exception.format_stacktrace_entry({module, function, arity, location})

  defp top_frame([{module, function, args, location} | _rest]) when is_list(args),
    do: Exception.format_stacktrace_entry({module, function, length(args), location})

  defp top_frame(_stacktrace), do: "unknown location"

  defp response_started? do
    receive do
      {:plug_conn, :sent} = sent ->
        send(self(), sent)
        true
    after
      0 -> false
    end
  end

  # A failing read may consume bytes without returning its updated state.
  # Even the last successful conn must therefore close HTTP/1 rather than
  # drain or reuse an uncertain body boundary. HTTP/2 keeps its stream behavior.
  defp close_failed_http1(conn) do
    if get_http_protocol(conn) in [:"HTTP/1.0", :"HTTP/1.1"],
      do: put_resp_header(conn, "connection", "close"),
      else: conn
  end

  defp clear_sensitive_response_state(conn) do
    headers =
      Enum.reject(conn.resp_headers, fn {name, _value} -> Credentials.sensitive_header?(name) end)

    %{conn | resp_headers: headers, resp_cookies: %{}}
  end

  # The shape is the path's, through the one decision `IxwayWeb.MachineApi`
  # makes for every machine error (ADR-0136): a dialect path keeps its
  # vendor's envelope byte for byte — a harness parses it — and ixway's own
  # surfaces (`/v1/systemone` under the gateway surface, `/v1/traces` under
  # telemetry) take `IxwayWeb.ErrorEnvelope`, with a sentence that says what
  # to do rather than a label.
  defp error_body(conn, surface) do
    MachineApi.error_body(conn.request_path, 500, failure_message(conn, surface))
  end

  defp failure_message(conn, :gateway) do
    if MachineApi.dialect?(conn.request_path),
      do: "internal gateway error",
      else:
        "Ixway failed while handling this request. Retry, and if it keeps failing, " <>
          "check the ixway server log."
  end

  defp failure_message(_conn, :telemetry),
    do:
      "Ixway failed while accepting this telemetry, and nothing was stored. Retry, and if it " <>
        "keeps failing, check the ixway server log."
end
