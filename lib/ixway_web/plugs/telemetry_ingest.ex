defmodule IxwayWeb.Plugs.TelemetryIngest do
  @moduledoc """
  The authenticated, bounded OTLP/HTTP receivers at `POST /v1/traces` and
  `POST /v1/logs`.

  Logs take the same credential (the `traces` scope), content types,
  compression, byte, record-count and per-second limits as spans. Only
  Codex `codex.tool_result` events are kept, and only their outcome
  (`Ixway.Execution.OTLPLogs`, ADR-0286); every other record is counted and
  dropped.
  """

  @behaviour Plug

  import Plug.Conn

  alias Ixway.Execution
  alias Ixway.Execution.{Ingest, OTLP, OTLPLogs}
  alias Ixway.Observe.ToolOutcomes
  alias Ixway.RateLimiter
  alias Ixway.Security.Bearer
  alias Ixway.Security.Credentials
  alias IxwayWeb.ErrorEnvelope
  alias IxwayWeb.Plugs.SensitiveErrorBoundary

  @absolute_max_bytes 16 * 1_024 * 1_024

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    SensitiveErrorBoundary.protect(conn, :telemetry, fn -> dispatch(conn, opts) end)
  end

  defp dispatch(%{request_path: "/v1/traces", method: "POST"} = conn, _opts) do
    content_type = conn |> get_req_header("content-type") |> List.first() || ""

    with {:ok, token} <- credential(conn),
         {:ok, _credential, project} <- Execution.authenticate(token, "traces"),
         :ok <- supported_content_type(content_type) do
      read_and_handle(conn, content_type, project, :traces)
    else
      {:error, :unauthorized} -> unauthorized(conn)
      :error -> unauthorized(conn)
      {:error, reason} -> refuse(conn, reason)
    end
    |> halt()
  end

  defp dispatch(%{request_path: "/v1/logs", method: "POST"} = conn, _opts) do
    content_type = conn |> get_req_header("content-type") |> List.first() || ""

    with {:ok, token} <- credential(conn),
         {:ok, _credential, project} <- Execution.authenticate(token, "traces"),
         :ok <- supported_content_type(content_type) do
      read_and_handle(conn, content_type, project, :logs)
    else
      {:error, :unauthorized} -> unauthorized(conn)
      :error -> unauthorized(conn)
      {:error, reason} -> refuse(conn, reason)
    end
    |> halt()
  end

  defp dispatch(%{request_path: "/v1/logs"} = conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> ErrorEnvelope.reply(
      :method_not_allowed,
      "Export logs with POST; this receiver accepts nothing else."
    )
    |> halt()
  end

  defp dispatch(%{request_path: "/v1/traces"} = conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> ErrorEnvelope.reply(
      :method_not_allowed,
      "Export traces with POST; this receiver accepts nothing else."
    )
    |> halt()
  end

  defp dispatch(conn, _opts), do: conn

  defp read_and_handle(conn, content_type, project, signal) do
    case read_request_body(conn, min(project.max_batch_bytes, @absolute_max_bytes)) do
      {:ok, body, advanced} ->
        SensitiveErrorBoundary.with_conn(advanced, fn ->
          handle_signal(signal, advanced, content_type, project, body)
        end)

      {:error, reason, advanced} ->
        SensitiveErrorBoundary.with_conn(advanced, fn -> refuse(advanced, reason) end)
    end
  end

  defp handle_signal(:traces, conn, content_type, project, body),
    do: handle_body(conn, content_type, project, body)

  defp handle_signal(:logs, conn, content_type, project, body),
    do: handle_logs(conn, content_type, project, body)

  # Decoding is where everything but the outcome is dropped, so nothing a
  # log record carried beyond it reaches storage, telemetry or a log line.
  defp handle_logs(conn, content_type, project, body) do
    with {:ok, body} <- decompress(conn, body, project.max_batch_bytes),
         {:ok, outcomes, counts} <- OTLPLogs.decode(content_type, body),
         :ok <- admit_logs(project, counts.received),
         :ok <- store_outcomes(project, outcomes) do
      :telemetry.execute(
        [:ixway, :execution, :logs],
        Map.put(counts, :kept, length(outcomes)),
        %{project_id: project.id}
      )

      respond_logs(conn, content_type, counts.rejected)
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp respond_logs(conn, request_content_type, rejected) do
    if String.contains?(request_content_type, "json") do
      {"application/json", body} = OTLPLogs.encode_response("application/json", rejected)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, body)
    else
      {"application/x-protobuf", body} =
        OTLPLogs.encode_response("application/x-protobuf", rejected)

      conn
      |> put_resp_content_type("application/x-protobuf")
      |> send_resp(200, body)
    end
  end

  defp admit_logs(project, count) do
    cond do
      count > project.max_spans_per_batch ->
        {:error, :too_many_spans}

      match?(
        {:deny, _},
        RateLimiter.hit({:otlp_logs, project.id}, 1_000, project.spans_per_second, count)
      ) ->
        {:error, :rate_limited}

      true ->
        :ok
    end
  end

  defp store_outcomes(project, outcomes) do
    ToolOutcomes.store(project.id, outcomes)
  rescue
    _failure -> {:error, :persistence_failed}
  end

  defp handle_body(conn, content_type, project, body) do
    with {:ok, body} <- decompress(conn, body, project.max_batch_bytes),
         {:ok, spans, rejected} <- OTLP.decode(content_type, body),
         spans = Credentials.redact_term(spans, Credentials.all_secret_values(conn.req_headers)),
         :ok <- Ingest.enqueue(project, spans, byte_size(body)) do
      respond(conn, content_type, rejected, rejection_message(rejected))
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp credential(conn) do
    candidates =
      get_req_header(conn, "x-ixway-telemetry-key") ++
        Bearer.tokens(get_req_header(conn, "authorization"))

    case candidates do
      [token | _rest] -> {:ok, token}
      [] -> {:error, :unauthorized}
    end
  end

  defp supported_content_type(content_type) do
    if String.contains?(content_type, ["application/x-protobuf", "application/json"]),
      do: :ok,
      else: {:error, :unsupported_content_type}
  end

  defp read_request_body(conn, max_bytes), do: read_request_body(conn, max_bytes, 0, [])

  defp read_request_body(conn, max_bytes, size, chunks) do
    SensitiveErrorBoundary.with_conn(conn, fn ->
      read_body_step(conn, max_bytes, size, chunks)
    end)
  end

  defp read_body_step(conn, max_bytes, size, chunks) do
    case Plug.Conn.read_body(conn, length: max_bytes + 1, read_length: 64 * 1_024) do
      {:ok, chunk, advanced} ->
        SensitiveErrorBoundary.with_conn(advanced, fn ->
          finish_body(advanced, chunk, max_bytes, size, chunks)
        end)

      {:more, chunk, advanced} ->
        SensitiveErrorBoundary.with_conn(advanced, fn ->
          continue_body(advanced, chunk, max_bytes, size, chunks)
        end)

      {:error, _reason} ->
        {:error, :invalid_payload, conn}
    end
  end

  defp finish_body(conn, chunk, max_bytes, size, chunks) do
    size = size + byte_size(chunk)

    if size > max_bytes,
      do: {:error, :body_too_large, conn},
      else: {:ok, IO.iodata_to_binary([chunks, chunk]), conn}
  end

  defp continue_body(conn, chunk, max_bytes, size, chunks) do
    size = size + byte_size(chunk)

    if size > max_bytes do
      {:error, :body_too_large, conn}
    else
      read_request_body(conn, max_bytes, size, [chunks, chunk])
    end
  end

  defp decompress(conn, body, max_bytes) do
    case get_req_header(conn, "content-encoding") do
      [] -> {:ok, body}
      ["identity"] -> {:ok, body}
      ["gzip"] -> gunzip(body, max_bytes)
      _other -> {:error, :invalid_compression}
    end
  end

  defp gunzip(body, max_bytes) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      safe_inflate(z, body, max_bytes, 0, [])
    catch
      _kind, _reason -> {:error, :invalid_compression}
    after
      :zlib.close(z)
    end
  end

  defp safe_inflate(z, input, max_bytes, size, chunks) do
    case :zlib.safeInflate(z, input) do
      {:continue, output} -> continue_inflate(z, output, max_bytes, size, chunks)
      {:finished, output} -> finish_inflate(output, max_bytes, size, chunks)
    end
  end

  defp continue_inflate(z, output, max_bytes, size, chunks) do
    size = size + IO.iodata_length(output)

    if size > max_bytes do
      {:error, :body_too_large}
    else
      safe_inflate(z, <<>>, max_bytes, size, [chunks, output])
    end
  end

  defp finish_inflate(output, max_bytes, size, chunks) do
    size = size + IO.iodata_length(output)

    if size > max_bytes,
      do: {:error, :body_too_large},
      else: {:ok, IO.iodata_to_binary([chunks, output])}
  end

  defp respond(conn, request_content_type, rejected, message) do
    if String.contains?(request_content_type, "json") do
      respond_json(conn, rejected, message)
    else
      respond_protobuf(conn, rejected, message)
    end
  end

  defp respond_json(conn, rejected, message) do
    {"application/json", body} = OTLP.encode_response("application/json", rejected, message)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  defp respond_protobuf(conn, rejected, message) do
    {"application/x-protobuf", body} =
      OTLP.encode_response("application/x-protobuf", rejected, message)

    conn
    |> put_resp_content_type("application/x-protobuf")
    |> send_resp(200, body)
  end

  defp rejection_message(0), do: ""
  defp rejection_message(count), do: "#{count} malformed spans rejected"

  # Every refusal is ixway's envelope (ADR-0136). OTLP exporters act on the
  # status and `retry-after`; the body is for the person reading the
  # exporter's log, so the message says what to change. The status is the
  # type's own (`IxwayWeb.ErrorEnvelope.status/1`), and the types here are
  # chosen so it is also what OTLP/HTTP asks for: 400 for data the receiver
  # cannot read (`malformed_request`), and 429 and 503 — the two statuses an
  # exporter retries — only for a refusal that retrying can clear.
  defp unauthorized(conn) do
    ErrorEnvelope.reply(
      conn,
      :unauthorized,
      "Missing or invalid telemetry credential. Send a project telemetry credential (ixt_…) " <>
        "with the traces scope as Authorization: Bearer or in the x-ixway-telemetry-key header."
    )
  end

  defp refuse(conn, :unsupported_content_type),
    do:
      ErrorEnvelope.reply(
        conn,
        :unsupported_media_type,
        "Send OTLP traces as application/x-protobuf or application/json."
      )

  defp refuse(conn, reason) when reason in [:body_too_large, :batch_too_large],
    do:
      ErrorEnvelope.reply(
        conn,
        :payload_too_large,
        "This batch is larger than the project's byte limit. Export smaller batches, " <>
          "or raise the project's batch limit."
      )

  defp refuse(conn, :too_many_spans),
    do:
      ErrorEnvelope.reply(
        conn,
        :payload_too_large,
        "This batch has more spans than the project's per-batch limit. Export smaller " <>
          "batches, or raise the project's span limit."
      )

  defp refuse(conn, :invalid_compression),
    do:
      ErrorEnvelope.reply(
        conn,
        :malformed_request,
        "The body could not be decompressed. Send it uncompressed or gzip-encoded, with a " <>
          "matching content-encoding header."
      )

  defp refuse(conn, :invalid_payload),
    do:
      ErrorEnvelope.reply(
        conn,
        :malformed_request,
        "The body is not a valid OTLP trace export for its content type."
      )

  defp refuse(conn, :rate_limited),
    do:
      conn
      |> put_resp_header("retry-after", "1")
      |> ErrorEnvelope.reply(
        :rate_limit_error,
        "This project is over its spans-per-second limit. Retry after the retry-after " <>
          "interval, or raise the project's rate."
      )

  defp refuse(conn, reason) when reason in [:queue_full, :unavailable],
    do:
      conn
      |> put_resp_header("retry-after", "1")
      |> ErrorEnvelope.reply(
        :unavailable,
        "Telemetry ingest is busy and did not accept this batch. Retry after the " <>
          "retry-after interval."
      )

  defp refuse(conn, reason) when reason in [:persistence_failed, :persistence_timeout],
    do:
      conn
      |> put_resp_header("retry-after", "1")
      |> ErrorEnvelope.reply(
        :unavailable,
        "The batch was not durably stored. Retry after the retry-after interval."
      )
end
