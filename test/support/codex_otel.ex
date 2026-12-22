defmodule Ixway.CodexOtel do
  @moduledoc """
  Synthetic Codex OTLP exports, shaped after codex-cli 0.166's real ones.

  The attribute set of a `codex.tool_result` record and the span tree under a
  code-mode `exec` call are Codex's. Every value is invented: no captured
  identity, argument or output is reproduced.
  """

  import Bitwise

  @doc "A random 16-byte trace id and 8-byte span id generator, hex encoded."
  def trace_id, do: hex(16)
  def span_id, do: hex(8)

  defp hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc """
  The span tree Codex exports for one code-mode call: the `exec` tool span
  (`tool_source = direct`, the model's call id), the handler, the nested tool
  span (`tool_source = code_mode`, its `exec-…` id) and the dispatch span the
  log record names. Returns `{spans, log_span_id}`.
  """
  def code_mode_spans(trace, model_call_id, nested_call_id, tool_name) do
    exec = span_id()
    handler = span_id()
    nested = span_id()
    dispatch = span_id()

    spans = [
      span(trace, exec, nil, "exec", %{
        "call_id" => model_call_id,
        "tool_name" => "exec",
        "tool_source" => "direct",
        "code.file.path" => "core/src/tools/router.rs",
        "thread.name" => "tokio-runtime-worker"
      }),
      span(trace, handler, exec, "code_mode.handler.execute", %{"call_id" => model_call_id}),
      span(trace, nested, handler, tool_name, %{
        "call_id" => nested_call_id,
        "tool_name" => tool_name,
        "tool_source" => "code_mode"
      }),
      span(trace, dispatch, nested, "dispatch_tool_call_with_state", %{"busy_ns" => 1200})
    ]

    {spans, dispatch}
  end

  @doc """
  codex-cli 0.169's shape: the program's calls run under a
  `code_mode.grpc.callback` span that starts a second trace, tied to the
  program's `code_mode.grpc.execute` span only by a shared `execution.id`.
  Returns `{spans, log_trace, log_span_id}`.
  """
  def callback_spans(trace, model_call_id, nested_call_id, tool_name) do
    {exec, handler, execute} = {span_id(), span_id(), span_id()}

    {callback_trace, callback, invoke, nested, dispatch} =
      {trace_id(), span_id(), span_id(), span_id(), span_id()}

    execution = Ecto.UUID.generate()

    spans = [
      span(trace, exec, nil, "exec", %{
        "call_id" => model_call_id,
        "tool_name" => "exec",
        "tool_source" => "direct"
      }),
      span(trace, handler, exec, "code_mode.handler.execute", %{"call_id" => model_call_id}),
      span(trace, execute, handler, "code_mode.grpc.execute", %{
        "call_id" => model_call_id,
        "execution.id" => execution
      }),
      span(callback_trace, callback, nil, "code_mode.grpc.callback", %{
        "execution.id" => execution,
        "invocation.id" => Ecto.UUID.generate()
      }),
      span(callback_trace, invoke, callback, "code_mode.broker.invoke_tool", %{
        "tool_name" => tool_name
      }),
      span(callback_trace, nested, invoke, tool_name, %{
        "call_id" => nested_call_id,
        "tool_name" => tool_name,
        "tool_source" => "code_mode"
      }),
      span(callback_trace, dispatch, nested, "dispatch_tool_call_with_state", %{"busy_ns" => 1200})
    ]

    {spans, callback_trace, dispatch}
  end

  @doc """
  The span tree for a direct (non-code-mode) call: its tool span
  (`tool_source = direct`, the model's call id) and the dispatch span the log
  record names. Returns `{spans, log_span_id}`.
  """
  def direct_spans(trace, model_call_id, tool_name) do
    tool = span_id()
    dispatch = span_id()

    spans = [
      span(trace, tool, nil, tool_name, %{
        "call_id" => model_call_id,
        "tool_name" => tool_name,
        "tool_source" => "direct"
      }),
      span(trace, dispatch, tool, "dispatch_tool_call_with_state", %{"busy_ns" => 900})
    ]

    {spans, dispatch}
  end

  defp span(trace, id, parent, name, attributes) do
    now = System.os_time(:nanosecond)

    %{
      "traceId" => trace,
      "spanId" => id,
      "parentSpanId" => parent || "",
      "name" => name,
      "kind" => 1,
      "startTimeUnixNano" => Integer.to_string(now - 5_000_000),
      "endTimeUnixNano" => Integer.to_string(now),
      "attributes" => key_values(attributes),
      "status" => %{"code" => 0}
    }
  end

  @doc "An OTLP JSON traces export."
  def traces_json(spans),
    do:
      Jason.encode!(%{
        "resourceSpans" => [
          %{
            "resource" => %{"attributes" => key_values(%{"service.name" => "codex_exec"})},
            "scopeSpans" => [%{"scope" => %{"name" => "codex"}, "spans" => spans}]
          }
        ]
      })

  @doc """
  One `codex.tool_result` record. `fields` overrides any attribute; the
  identity attributes are present, as Codex sends them, so tests can assert
  they never survive the boundary.
  """
  def tool_result(trace, span, fields) do
    attributes =
      Map.merge(
        %{
          "event.name" => "codex.tool_result",
          "event.timestamp" => "2026-11-09T12:00:00.000Z",
          "conversation.id" => "01a1c14f-0000-7000-8000-000000000001",
          "app.version" => "0.166.0",
          "auth_mode" => "Chatgpt",
          "user.account_id" => "acct-synthetic-0001",
          "user.email" => "synthetic.person@example.test",
          "terminal.type" => "unknown",
          "model" => "gpt-test",
          "slug" => "gpt-test",
          "tool_name" => "exec_command",
          "tool_namespace" => "functions",
          "call_id" => "exec-00000000-0000-4000-8000-000000000001",
          "duration_ms" => "91",
          "success" => "true",
          "output_truncated" => false,
          "mcp_server" => "",
          "mcp_server_origin" => "",
          "agent_name" => "",
          "tool_result_seq" => 2,
          "arguments" =>
            ~s({"cmd":"python3 scripts/refresh_rates.py","workdir":"/w","yield_time_ms":1000}),
          "output" =>
            "Chunk ID: 1a2b\nWall time: 0.0909 seconds\nProcess exited with code 2\n" <>
              "Original token count: 12\nOutput:\nSECRET-OUTPUT-LINE\n"
        },
        fields
      )

    %{
      "timeUnixNano" => "0",
      "observedTimeUnixNano" => Integer.to_string(System.os_time(:nanosecond)),
      "severityNumber" => 9,
      "severityText" => "INFO",
      "body" => %{"stringValue" => "tool result"},
      "attributes" => key_values(attributes),
      "flags" => 1,
      "traceId" => trace,
      "spanId" => span,
      "eventName" => "event otel/src/tool_result.rs:54"
    }
  end

  @doc "Any other Codex log record."
  def other_event(name),
    do: %{
      "timeUnixNano" => "0",
      "attributes" => key_values(%{"event.name" => name, "user.email" => "x@example.test"})
    }

  @doc "An OTLP JSON logs export."
  def logs_json(records),
    do:
      Jason.encode!(%{
        "resourceLogs" => [
          %{
            "resource" => %{"attributes" => key_values(%{"service.name" => "codex_exec"})},
            "scopeLogs" => [
              %{"scope" => %{"name" => "codex_otel::metrics::client"}, "logRecords" => records}
            ]
          }
        ]
      })

  @doc "The same logs export as OTLP protobuf."
  def logs_protobuf(records) do
    record_bytes =
      Enum.map(records, fn record ->
        attributes =
          Enum.map(record["attributes"], fn %{"key" => key, "value" => value} ->
            field(6, field(1, key) <> field(2, any_value(value)))
          end)

        IO.iodata_to_binary([
          attributes,
          optional_bytes(9, record["traceId"]),
          optional_bytes(10, record["spanId"]),
          if(record["eventName"], do: field(12, record["eventName"]), else: <<>>)
        ])
      end)

    scope = IO.iodata_to_binary(Enum.map(record_bytes, &field(2, &1)))
    resource = field(2, scope)
    field(1, resource)
  end

  defp optional_bytes(_number, nil), do: <<>>
  defp optional_bytes(number, hex), do: field(number, Base.decode16!(hex, case: :mixed))

  defp any_value(%{"stringValue" => value}), do: field(1, value)
  defp any_value(%{"boolValue" => value}), do: varint_field(2, if(value, do: 1, else: 0))
  defp any_value(%{"intValue" => value}), do: varint_field(3, String.to_integer(value))

  defp field(number, value) when is_binary(value),
    do: varint(number <<< 3 ||| 2) <> varint(byte_size(value)) <> value

  defp varint_field(number, value), do: varint(number <<< 3) <> varint(value)

  defp varint(value) when value < 128, do: <<value>>
  defp varint(value), do: <<(value &&& 0x7F) ||| 0x80>> <> varint(value >>> 7)

  defp key_values(map) do
    Enum.map(map, fn {key, value} -> %{"key" => key, "value" => value(value)} end)
  end

  defp value(value) when is_binary(value), do: %{"stringValue" => value}
  defp value(value) when is_boolean(value), do: %{"boolValue" => value}
  defp value(value) when is_integer(value), do: %{"intValue" => Integer.to_string(value)}
end
