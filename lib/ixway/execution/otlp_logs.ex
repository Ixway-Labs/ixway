defmodule Ixway.Execution.OTLPLogs do
  @moduledoc """
  The OTLP logs boundary (ADR-0286): reads an `ExportLogsServiceRequest`,
  protobuf or proto-JSON, and keeps **only the outcome** of each Codex
  `codex.tool_result` event.

  Everything else is discarded here, before anything is stored or logged:
  every other event, and from a tool result its `arguments`, `output`,
  `user.email`, `user.account_id` and every attribute not listed below. What
  survives is structural:

    * `call_id`, the trace and span ids, and `conversation.id`, which join
      the event to the span tree and the session;
    * the tool's name, its namespace joined with `__` the way a code-mode
      program spells it (`mcp__<server>` + `<tool>` →
      `mcp__<server>__<tool>`);
    * `success`, `duration_ms`, `output_truncated`;
    * for an MCP call, `mcp_server` and `mcp_server_origin`: `stdio` for a
      local process, else the configured URL's origin. The origin is rebuilt
      from its scheme, host and port, so no path, query or user info
      survives, and anything else is dropped;
    * the exit code, parsed from the output's header and then forgotten;
    * the canonical SHA-256 of the arguments, the digest
      `nested_tool_calls.input_sha256` holds, so an event can be matched to
      the call it reports on.

  `success` only means the tool ran: Codex reports an `exec_command` that
  exited 2 as successful, so the exit code is what says it failed.
  """

  alias Ixway.Execution.OTLP
  alias Ixway.Observe.NetworkTargets.Address
  alias Ixway.Observe.ToolCalls

  @event "codex.tool_result"
  @max_id_bytes 255
  @header_bytes 4_096

  @type outcome :: %{
          trace_id: binary() | nil,
          span_id: binary() | nil,
          call_id: String.t(),
          tool_name: String.t(),
          conversation_id: String.t() | nil,
          success: boolean() | nil,
          exit_code: integer() | nil,
          duration_ms: non_neg_integer() | nil,
          output_truncated: boolean() | nil,
          arguments_sha256: binary() | nil,
          seq: non_neg_integer() | nil,
          mcp?: boolean(),
          mcp_server: String.t() | nil,
          mcp_server_origin: String.t() | nil
        }

  @type counts :: %{
          received: non_neg_integer(),
          rejected: non_neg_integer(),
          ignored: non_neg_integer()
        }

  @doc """
  Decodes a logs export. `rejected` counts tool-result events too malformed
  to use; `ignored` counts every other record, accepted and dropped.
  """
  @spec decode(content_type :: String.t(), body :: binary()) ::
          {:ok, [outcome()], counts()} | {:error, atom()}
  def decode(content_type, body) when is_binary(body) do
    cond do
      String.contains?(content_type, "json") -> decode_json(body)
      String.contains?(content_type, "protobuf") -> decode_protobuf(body)
      true -> {:error, :unsupported_content_type}
    end
  end

  @doc """
  The response a logs exporter expects: empty on full success, else a
  `partialSuccess` naming the rejected records.
  """
  @spec encode_response(String.t(), non_neg_integer()) :: {String.t(), binary()}
  def encode_response(content_type, 0), do: OTLP.encode_response(content_type, 0, "")

  def encode_response(content_type, rejected),
    do:
      OTLP.encode_response(
        content_type,
        rejected,
        "#{rejected} malformed tool-result records rejected",
        "rejectedLogRecords"
      )

  # -- proto-JSON --------------------------------------------------------------

  defp decode_json(body) do
    with {:ok, %{} = payload} <- Jason.decode(body),
         resources when is_list(resources) <- payload["resourceLogs"] || [] do
      resources
      |> Enum.flat_map(fn resource -> List.wrap(resource["scopeLogs"]) end)
      |> Enum.flat_map(fn scope -> List.wrap(scope["logRecords"]) end)
      |> Enum.map(&json_record/1)
      |> tally()
    else
      _invalid -> {:error, :invalid_payload}
    end
  rescue
    _invalid -> {:error, :invalid_payload}
  end

  defp json_record(%{} = record) do
    attributes = OTLP.json_attribute_map(List.wrap(record["attributes"]))

    record(
      record["eventName"],
      attributes,
      json_id(record["traceId"], 16),
      json_id(record["spanId"], 8)
    )
  end

  defp json_record(_invalid), do: :ignored

  defp json_id(hex, size) when is_binary(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, id} when byte_size(id) == size -> nonzero(id)
      _invalid -> nil
    end
  end

  defp json_id(_missing, _size), do: nil

  # -- protobuf ----------------------------------------------------------------

  defp decode_protobuf(body) do
    body
    |> OTLP.wire_fields()
    |> OTLP.wire_values(1)
    |> Enum.flat_map(fn resource -> resource |> OTLP.wire_fields() |> OTLP.wire_values(2) end)
    |> Enum.flat_map(fn scope -> scope |> OTLP.wire_fields() |> OTLP.wire_values(2) end)
    |> Enum.map(&protobuf_record/1)
    |> tally()
  rescue
    _invalid -> {:error, :invalid_payload}
  end

  defp protobuf_record(bytes) do
    fields = OTLP.wire_fields(bytes)
    attributes = fields |> OTLP.wire_values(6) |> OTLP.protobuf_key_values()

    record(
      OTLP.wire_first(fields, 12),
      attributes,
      protobuf_id(OTLP.wire_first(fields, 9), 16),
      protobuf_id(OTLP.wire_first(fields, 10), 8)
    )
  end

  defp protobuf_id(id, size) when is_binary(id) and byte_size(id) == size, do: nonzero(id)
  defp protobuf_id(_id, _size), do: nil

  defp nonzero(id), do: if(id == :binary.copy(<<0>>, byte_size(id)), do: nil, else: id)

  # -- one record ----------------------------------------------------------------

  defp record(event_name, attributes, trace_id, span_id) do
    # Codex names the event in the `event.name` attribute; its record-level
    # `eventName` is the emitting source location.
    if (attributes["event.name"] || event_name) == @event,
      do: outcome(attributes, trace_id, span_id),
      else: :ignored
  end

  defp outcome(attributes, trace_id, span_id) do
    with call_id when is_binary(call_id) <- bounded(attributes["call_id"]),
         name when is_binary(name) <- bounded(attributes["tool_name"]),
         {:ok, tool_name} <- tool_name(name, attributes["tool_namespace"]) do
      {:ok,
       %{
         trace_id: trace_id,
         span_id: span_id,
         call_id: call_id,
         tool_name: tool_name,
         conversation_id: bounded(attributes["conversation.id"]),
         success: boolean(attributes["success"]),
         exit_code: exit_code(attributes["output"]),
         duration_ms: non_negative(attributes["duration_ms"]),
         output_truncated: boolean(attributes["output_truncated"]),
         arguments_sha256: arguments_sha256(attributes["arguments"]),
         seq: non_negative(attributes["tool_result_seq"]),
         mcp?: mcp?(attributes),
         mcp_server: bounded(attributes["mcp_server"]),
         mcp_server_origin: server_origin(attributes["mcp_server_origin"])
       }}
    else
      _malformed -> :rejected
    end
  end

  defp tally(results) do
    outcomes = for {:ok, outcome} <- results, do: outcome

    {:ok, outcomes,
     %{
       received: length(results),
       rejected: Enum.count(results, &(&1 == :rejected)),
       ignored: Enum.count(results, &(&1 == :ignored))
     }}
  end

  defp tool_name(name, namespace) when namespace in [nil, "", "functions"], do: {:ok, name}

  defp tool_name(name, namespace) when is_binary(namespace) do
    joined = namespace <> "__" <> name
    if byte_size(joined) <= @max_id_bytes, do: {:ok, joined}, else: :error
  end

  defp tool_name(_name, _namespace), do: :error

  defp mcp?(attributes),
    do:
      (is_binary(attributes["mcp_server"]) and attributes["mcp_server"] != "") or
        String.starts_with?(to_string(attributes["tool_namespace"] || ""), "mcp__")

  # Codex's `McpServerOrigin`: `stdio`, or `Url::origin()` of the configured
  # URL. Rebuilt by the shared origin rule so nothing past the port can ride
  # along; userinfo is refused, since `Url::origin()` never has any.
  defp server_origin("stdio"), do: "stdio"

  defp server_origin(value) when is_binary(value) and byte_size(value) <= @max_id_bytes,
    do: Address.origin(value, userinfo: :reject)

  defp server_origin(_value), do: nil

  defp bounded(value) when is_binary(value) and value != "" and byte_size(value) <= @max_id_bytes,
    do: value

  defp bounded(_value), do: nil

  defp boolean(value) when is_boolean(value), do: value
  defp boolean("true"), do: true
  defp boolean("false"), do: false
  defp boolean(_value), do: nil

  defp non_negative(value) when is_integer(value) and value >= 0, do: value

  defp non_negative(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> integer
      _invalid -> nil
    end
  end

  defp non_negative(_value), do: nil

  @exit ~r/(?:\A|\n)(?:Process exited with code|Exit code:) (-?\d{1,9})[ \r]*(?:\n|\z)/

  # The header only: the same words inside the command's own output are not
  # its status.
  defp exit_code(output) when is_binary(output) do
    header =
      output
      |> binary_part(0, min(byte_size(output), @header_bytes))
      |> :binary.split("\nOutput:")
      |> hd()

    case Regex.run(@exit, header, capture: :all_but_first) do
      [code] -> String.to_integer(code)
      nil -> nil
    end
  end

  defp exit_code(_output), do: nil

  defp arguments_sha256(arguments) when is_binary(arguments) do
    case Jason.decode(arguments) do
      {:ok, decoded} -> ToolCalls.input_sha256(%{"input" => decoded})
      {:error, _not_json} -> nil
    end
  end

  defp arguments_sha256(_arguments), do: nil
end
