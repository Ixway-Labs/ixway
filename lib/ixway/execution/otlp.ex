defmodule Ixway.Execution.OTLP do
  @moduledoc """
  A dependency-free OTLP trace boundary adapter.

  OTLP's protobuf schema is deliberately small enough at this boundary to
  decode with a strict wire reader. The adapter accepts the stable binary and
  proto-JSON encodings, then immediately normalizes both into one ixway-owned
  span shape so upstream semantic-convention churn does not become storage
  churn.
  """

  import Bitwise

  alias Ixway.Execution.Adapter

  @type span :: map()
  @max_events_per_span 128

  @content_keys ~w(
    gen_ai.prompt gen_ai.completion gen_ai.input.messages gen_ai.output.messages
    gen_ai.tool.definitions gen_ai.tool.call.arguments gen_ai.tool.call.result
    input.value output.value tool.arguments tool.result tool.parameters tool.description
    retrieval.documents llm.input_messages llm.output_messages llm.prompt_template.template
    openinference.span.inputs openinference.span.outputs
    ixway.outcome.value.text ixway.outcome.value.json
  )

  @doc "Decodes an OTLP trace export according to its JSON or Protobuf content type."
  @spec decode(content_type :: String.t(), body :: binary()) ::
          {:ok, [span()], rejected :: non_neg_integer()} | {:error, atom()}
  def decode(content_type, body) when is_binary(body) do
    cond do
      String.contains?(content_type, "json") -> decode_json(body)
      String.contains?(content_type, "protobuf") -> decode_protobuf(body)
      true -> {:error, :unsupported_content_type}
    end
  end

  @doc "Encodes the collector response with the requested partial-success count field."
  @spec encode_response(
          content_type :: String.t(),
          rejected :: non_neg_integer(),
          message :: String.t(),
          rejected_key :: String.t()
        ) ::
          {String.t(), binary()}
  def encode_response(content_type, rejected, message, rejected_key \\ "rejectedSpans") do
    if String.contains?(content_type, "json") do
      body =
        if rejected == 0 do
          "{}"
        else
          Jason.encode!(%{
            "partialSuccess" => %{
              rejected_key => Integer.to_string(rejected),
              "errorMessage" => message
            }
          })
        end

      {"application/json", body}
    else
      partial =
        if rejected == 0, do: <<>>, else: field_varint(1, rejected) <> field_bytes(2, message)

      body = if partial == <<>>, do: <<>>, else: field_bytes(1, partial)
      {"application/x-protobuf", body}
    end
  end

  # The wire readers, shared with `Ixway.Execution.OTLPLogs` so the logs
  # boundary decodes protobuf and proto-JSON exactly as this one does.
  @doc false
  @spec wire_fields(binary()) :: map()
  def wire_fields(bytes), do: fields!(bytes)

  @doc false
  @spec wire_values(map(), pos_integer()) :: list()
  def wire_values(fields, number), do: values(fields, number)

  @doc false
  @spec wire_first(map(), pos_integer()) :: term()
  def wire_first(fields, number), do: first(fields, number)

  @doc false
  @spec protobuf_key_values([binary()]) :: map()
  def protobuf_key_values(entries), do: protobuf_attributes(entries)

  @doc false
  @spec json_attribute_map([map()]) :: map()
  def json_attribute_map(entries), do: json_attributes(entries)

  @doc "Separates structural attributes from redacted content fields."
  @spec split_attributes(map()) :: {map(), map()}
  def split_attributes(attributes) do
    {structural, content} = partition_attributes(attributes)
    {structural, redact_content(content)}
  end

  @doc "Builds an OTLP proto-JSON export containing one retained structural span and its events."
  @spec export_payload(Ixway.Execution.Span.t()) :: map()
  def export_payload(span) do
    %{
      "resourceSpans" => [
        %{
          "resource" => %{"attributes" => json_key_values(span.resource)},
          "scopeSpans" => [
            %{
              "scope" => %{
                "name" => span.scope_name || "ixway",
                "version" => span.scope_version || ""
              },
              "schemaUrl" => span.schema_url,
              "spans" => [
                %{
                  "traceId" => Base.encode16(span.trace_id, case: :lower),
                  "spanId" => Base.encode16(span.span_id, case: :lower),
                  "parentSpanId" => encode_optional_id(span.parent_span_id),
                  "name" => span.name,
                  "kind" => span.otel_kind || 0,
                  "startTimeUnixNano" => datetime_nanos(span.started_at),
                  "endTimeUnixNano" => datetime_nanos(span.ended_at),
                  "attributes" => json_key_values(span.attributes),
                  "droppedAttributesCount" => span.dropped_attributes_count || 0,
                  "events" => export_events(span),
                  "droppedEventsCount" => span.dropped_events_count || 0,
                  "status" => %{
                    "code" => span.status_code || 0,
                    "message" => span.status_message || ""
                  }
                }
              ]
            }
          ]
        }
      ]
    }
  end

  @doc false
  @spec partition_attributes(map()) :: {map(), map()}
  def partition_attributes(attributes) do
    attributes
    |> Enum.reject(fn {key, _value} -> secret_key?(key) end)
    |> Enum.split_with(fn {key, _value} -> content_key?(key) end)
    |> then(fn {content, structural} -> {Map.new(structural), Map.new(content)} end)
  end

  defp decode_json(body) do
    with {:ok, payload} <- Jason.decode(body),
         resource_spans when is_list(resource_spans) <- payload["resourceSpans"] || [] do
      spans = Enum.flat_map(resource_spans, &json_resource_spans/1)
      {:ok, spans, json_span_count(resource_spans) - length(spans)}
    else
      _invalid -> {:error, :invalid_payload}
    end
  rescue
    _invalid -> {:error, :invalid_payload}
  end

  defp json_resource_spans(resource_span) do
    resource = json_attributes(get_in(resource_span, ["resource", "attributes"]) || [])
    resource_schema = resource_span["schemaUrl"]

    Enum.flat_map(
      resource_span["scopeSpans"] || [],
      &json_scope_spans(&1, resource, resource_schema)
    )
  end

  defp json_scope_spans(scope_spans, resource, resource_schema) do
    scope = scope_spans["scope"] || %{}
    schema_url = scope_spans["schemaUrl"] || resource_schema

    Enum.flat_map(
      scope_spans["spans"] || [],
      &json_normalized_span(&1, resource, scope, schema_url)
    )
  end

  defp json_normalized_span(span, resource, scope, schema_url) do
    case json_span(span, resource, scope, schema_url) do
      {:ok, normalized} -> [normalized]
      :error -> []
    end
  end

  defp json_span(span, resource, scope, schema_url) do
    with {:ok, trace_id} <- decode_json_id(span["traceId"], 16),
         {:ok, span_id} <- decode_json_id(span["spanId"], 8),
         {:ok, parent_span_id} <- optional_json_id(span["parentSpanId"], 8),
         {:ok, started_at} <- nanos_to_datetime(span["startTimeUnixNano"]),
         {:ok, ended_at} <- nanos_to_datetime(span["endTimeUnixNano"]),
         true <- not DateTime.after?(started_at, ended_at),
         name when is_binary(name) and name != "" <- span["name"] do
      attributes = json_attributes(span["attributes"] || [])
      {events, decoder_dropped_events} = json_events(span["events"])

      {:ok,
       normalized_span(%{
         trace_id: trace_id,
         span_id: span_id,
         parent_span_id: parent_span_id,
         name: name,
         otel_kind: int(span["kind"], 0),
         started_at: started_at,
         ended_at: ended_at,
         status_code: int(get_in(span, ["status", "code"]), 0),
         status_message: get_in(span, ["status", "message"]),
         attributes: attributes,
         resource: resource,
         scope_name: scope["name"],
         scope_version: scope["version"],
         schema_url: schema_url,
         links: Enum.flat_map(span["links"] || [], &json_link/1),
         events: events,
         dropped_attributes_count: int(span["droppedAttributesCount"], 0),
         dropped_events_count: int(span["droppedEventsCount"], 0) + decoder_dropped_events,
         flags: int(span["flags"], 0)
       })}
    else
      _invalid -> :error
    end
  end

  defp json_link(link) do
    with {:ok, trace_id} <- decode_json_id(link["traceId"], 16),
         {:ok, span_id} <- decode_json_id(link["spanId"], 8) do
      [
        %{
          trace_id: trace_id,
          span_id: span_id,
          attributes: json_attributes(link["attributes"] || [])
        }
      ]
    else
      _invalid -> []
    end
  end

  defp json_events(events) when is_list(events) do
    {bounded, overflow} = Enum.split(events, @max_events_per_span)

    {decoded, malformed} =
      bounded
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {event, index}, {accepted, rejected} ->
        case json_event(event, index) do
          {:ok, normalized} -> {[normalized | accepted], rejected}
          :error -> {accepted, rejected + 1}
        end
      end)

    {Enum.reverse(decoded), malformed + length(overflow)}
  end

  defp json_events(_missing_or_invalid), do: {[], 0}

  defp json_event(event, index) when is_map(event) do
    with name when is_binary(name) and name != "" and byte_size(name) <= 255 <- event["name"],
         {:ok, occurred_at} <- nanos_to_datetime(event["timeUnixNano"]) do
      {:ok,
       %{
         event_index: index,
         name: name,
         occurred_at: occurred_at,
         attributes: json_attributes(event["attributes"] || []),
         dropped_attributes_count: int(event["droppedAttributesCount"], 0)
       }}
    else
      _invalid -> :error
    end
  end

  defp json_event(_invalid, _index), do: :error

  defp json_attributes(entries) when is_list(entries) do
    Enum.reduce(entries, %{}, fn
      %{"key" => key, "value" => value}, attributes when is_binary(key) and is_map(value) ->
        Map.put(attributes, key, json_any_value(value))

      _invalid, attributes ->
        attributes
    end)
  end

  defp json_attributes(_invalid), do: %{}

  defp json_any_value(%{"stringValue" => value}), do: value
  defp json_any_value(%{"boolValue" => value}), do: value
  defp json_any_value(%{"intValue" => value}), do: int(value, 0)
  defp json_any_value(%{"doubleValue" => value}), do: value
  defp json_any_value(%{"bytesValue" => value}), do: %{"bytes_sha256" => hash_base64(value)}

  defp json_any_value(%{"arrayValue" => %{"values" => values}}),
    do: Enum.map(values, &json_any_value/1)

  defp json_any_value(%{"kvlistValue" => %{"values" => values}}), do: json_attributes(values)
  defp json_any_value(_unknown), do: nil

  defp json_key_values(attributes) do
    Enum.map(attributes || %{}, fn {key, value} ->
      %{"key" => key, "value" => json_export_value(value)}
    end)
  end

  defp json_export_value(value) when is_binary(value), do: %{"stringValue" => value}
  defp json_export_value(value) when is_boolean(value), do: %{"boolValue" => value}

  defp json_export_value(value) when is_integer(value),
    do: %{"intValue" => Integer.to_string(value)}

  defp json_export_value(value) when is_float(value), do: %{"doubleValue" => value}

  defp json_export_value(value) when is_list(value),
    do: %{"arrayValue" => %{"values" => Enum.map(value, &json_export_value/1)}}

  defp json_export_value(value) when is_map(value),
    do: %{"kvlistValue" => %{"values" => json_key_values(value)}}

  defp json_export_value(value), do: %{"stringValue" => inspect(value)}

  defp encode_optional_id(nil), do: ""
  defp encode_optional_id(value), do: Base.encode16(value, case: :lower)
  defp datetime_nanos(value), do: value |> DateTime.to_unix(:nanosecond) |> Integer.to_string()

  defp export_events(%{events: %Ecto.Association.NotLoaded{}}), do: []
  defp export_events(%{events: nil}), do: []

  defp export_events(%{events: events}) when is_list(events) do
    Enum.map(events, fn event ->
      %{
        "name" => event.name,
        "timeUnixNano" => datetime_nanos(event.occurred_at),
        "attributes" => json_key_values(event.attributes),
        "droppedAttributesCount" => event.dropped_attributes_count || 0
      }
    end)
  end

  defp export_events(_span), do: []

  defp decode_protobuf(body) do
    spans =
      body
      |> fields!()
      |> values(1)
      |> Enum.flat_map(&protobuf_resource_spans/1)

    {:ok, spans, protobuf_span_count(body) - length(spans)}
  rescue
    _invalid -> {:error, :invalid_payload}
  end

  defp json_span_count(resource_spans) do
    Enum.reduce(resource_spans, 0, fn resource_span, count ->
      count + Enum.reduce(resource_span["scopeSpans"] || [], 0, &(length(&1["spans"] || []) + &2))
    end)
  end

  defp protobuf_span_count(body) do
    body
    |> fields!()
    |> values(1)
    |> Enum.reduce(0, fn resource_bytes, count ->
      count +
        (resource_bytes
         |> fields!()
         |> values(2)
         |> Enum.reduce(0, fn scope_bytes, scope_count ->
           scope_count + (scope_bytes |> fields!() |> values(2) |> length())
         end))
    end)
  end

  defp protobuf_resource_spans(bytes) do
    fields = fields!(bytes)
    resource = fields |> first(1) |> protobuf_resource()
    resource_schema = first(fields, 3)

    fields
    |> values(2)
    |> Enum.flat_map(&protobuf_scope_spans(&1, resource, resource_schema))
  end

  defp protobuf_resource(nil), do: %{}
  defp protobuf_resource(bytes), do: bytes |> fields!() |> values(1) |> protobuf_attributes()

  defp protobuf_scope_spans(bytes, resource, resource_schema) do
    fields = fields!(bytes)
    scope = protobuf_scope(first(fields, 1))
    schema_url = first(fields, 3) || resource_schema

    fields
    |> values(2)
    |> Enum.flat_map(fn bytes ->
      case protobuf_span(bytes, resource, scope, schema_url) do
        {:ok, span} -> [span]
        :error -> []
      end
    end)
  end

  defp protobuf_scope(nil), do: %{}

  defp protobuf_scope(bytes) do
    fields = fields!(bytes)
    %{name: first(fields, 1), version: first(fields, 2)}
  end

  defp protobuf_span(bytes, resource, scope, schema_url) do
    fields = fields!(bytes)
    trace_id = first(fields, 1)
    span_id = first(fields, 2)
    name = first(fields, 5)

    with true <- valid_id?(trace_id, 16),
         true <- valid_id?(span_id, 8),
         {:ok, parent_span_id} <- optional_protobuf_id(first(fields, 4), 8),
         true <- is_binary(name) and name != "",
         {:ok, started_at} <- fields |> first(7) |> fixed64() |> nanos_to_datetime(),
         {:ok, ended_at} <- fields |> first(8) |> fixed64() |> nanos_to_datetime(),
         true <- not DateTime.after?(started_at, ended_at) do
      status = maybe_fields(first(fields, 15))
      attributes = fields |> values(9) |> protobuf_attributes()
      {events, decoder_dropped_events} = fields |> values(11) |> protobuf_events()

      {:ok,
       normalized_span(%{
         trace_id: trace_id,
         span_id: span_id,
         parent_span_id: parent_span_id,
         name: name,
         otel_kind: first(fields, 6) || 0,
         started_at: started_at,
         ended_at: ended_at,
         status_code: first(status, 3) || 0,
         status_message: first(status, 2),
         attributes: attributes,
         resource: resource,
         scope_name: scope[:name],
         scope_version: scope[:version],
         schema_url: schema_url,
         links: fields |> values(13) |> Enum.flat_map(&protobuf_link/1),
         events: events,
         dropped_attributes_count: first(fields, 10) || 0,
         dropped_events_count: (first(fields, 12) || 0) + decoder_dropped_events,
         flags: fields |> first(16) |> protobuf_uint32(0)
       })}
    else
      _invalid -> :error
    end
  end

  defp protobuf_link(bytes) do
    fields = fields!(bytes)
    trace_id = first(fields, 1)
    span_id = first(fields, 2)

    if valid_id?(trace_id, 16) and valid_id?(span_id, 8) do
      [
        %{
          trace_id: trace_id,
          span_id: span_id,
          attributes: fields |> values(4) |> protobuf_attributes()
        }
      ]
    else
      []
    end
  end

  defp protobuf_events(events) do
    {bounded, overflow} = Enum.split(events, @max_events_per_span)

    {decoded, malformed} =
      bounded
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {bytes, index}, {accepted, rejected} ->
        case protobuf_event(bytes, index) do
          {:ok, normalized} -> {[normalized | accepted], rejected}
          :error -> {accepted, rejected + 1}
        end
      end)

    {Enum.reverse(decoded), malformed + length(overflow)}
  end

  defp protobuf_event(bytes, index) do
    fields = fields!(bytes)

    with name when is_binary(name) and name != "" and byte_size(name) <= 255 <- first(fields, 2),
         {:ok, occurred_at} <- fields |> first(1) |> fixed64() |> nanos_to_datetime() do
      {:ok,
       %{
         event_index: index,
         name: name,
         occurred_at: occurred_at,
         attributes: fields |> values(3) |> protobuf_attributes(),
         dropped_attributes_count: first(fields, 4) || 0
       }}
    else
      _invalid -> :error
    end
  end

  defp protobuf_attributes(entries) do
    Enum.reduce(entries, %{}, fn bytes, attributes ->
      fields = fields!(bytes)
      key = first(fields, 1)

      if is_binary(key) do
        Map.put(attributes, key, protobuf_any_value(first(fields, 2)))
      else
        attributes
      end
    end)
  end

  defp protobuf_any_value(nil), do: nil

  defp protobuf_any_value(bytes) do
    fields = fields!(bytes)

    cond do
      value = first(fields, 1) ->
        value

      not is_nil(value = first(fields, 2)) ->
        value != 0

      value = first(fields, 3) ->
        value

      value = first(fields, 4) ->
        decode_double(value)

      value = first(fields, 5) ->
        value |> fields!() |> values(1) |> Enum.map(&protobuf_any_value/1)

      value = first(fields, 6) ->
        value |> fields!() |> values(1) |> protobuf_attributes()

      value = first(fields, 7) ->
        %{"bytes_sha256" => hash(value)}

      true ->
        nil
    end
  end

  defp normalized_span(span) do
    span
    |> Map.put(:sampled, band(span.flags, 1) == 1)
    |> Adapter.normalize(convention_version(span))
  end

  defp convention_version(span),
    do: span.schema_url || span.scope_version || "otlp-v1"

  defp content_key?(key) do
    key in @content_keys or
      feedback_content_key?(key) or
      String.starts_with?(key, [
        "input.",
        "output.",
        "openai.agents.input",
        "openai.agents.output",
        "openai.agents.function_input",
        "openai.agents.function_output",
        "openai.agents.from_agent",
        "openai.agents.to_agent",
        "gen_ai.input.",
        "gen_ai.output.",
        "gen_ai.tool.call.",
        "llm.input_",
        "llm.output_",
        "llm.prompt_template.template",
        "retrieval.documents.",
        "embedding.embeddings.",
        "exception.message",
        "exception.stacktrace",
        "http.request.header.",
        "http.response.header.",
        "url.",
        "server.address",
        "network.peer.address",
        "mcp.",
        "provider.request.body",
        "provider.response.body"
      ]) or path_key?(key)
  end

  defp path_key?(key) do
    key in ["file.path", "filesystem.path", "process.executable.path"] or
      String.ends_with?(key, [".file.path", ".filesystem.path"])
  end

  defp feedback_content_key?(key) do
    String.ends_with?(key, [".explanation", ".metadata"]) and
      (String.contains?(key, ".annotation.") or String.contains?(key, ".evaluation."))
  end

  defp secret_key?(key) do
    normalized = String.downcase(key)

    String.contains?(normalized, [
      "authorization",
      "api_key",
      "apikey",
      "access_token",
      "password",
      "secret"
    ])
  end

  defp redact_content(content) do
    Map.new(content, fn {key, value} ->
      encoded = Jason.encode!(value)
      {key, %{"sha256" => hash(encoded), "bytes" => byte_size(encoded)}}
    end)
  end

  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp hash_base64(value) do
    case Base.decode64(value) do
      {:ok, bytes} -> hash(bytes)
      :error -> hash("")
    end
  end

  defp decode_json_id(nil, _size), do: :error

  defp decode_json_id(hex, size) when is_binary(hex) do
    case Base.decode16(hex, case: :mixed) do
      {:ok, value} when byte_size(value) == size ->
        if all_zero?(value), do: :error, else: {:ok, value}

      _invalid ->
        :error
    end
  end

  defp optional_json_id(nil, _size), do: {:ok, nil}
  defp optional_json_id("", _size), do: {:ok, nil}
  defp optional_json_id(value, size), do: decode_json_id(value, size)

  defp nanos_to_datetime(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> nanos_to_datetime(integer)
      _invalid -> :error
    end
  end

  defp nanos_to_datetime(value) when is_integer(value) and value >= 0 do
    case DateTime.from_unix(value, :nanosecond) do
      {:ok, datetime} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp nanos_to_datetime(_invalid), do: :error

  defp int(nil, default), do: default
  defp int(value, _default) when is_integer(value), do: value

  defp int(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _invalid -> default
    end
  end

  defp int(_invalid, default), do: default

  defp optional_protobuf_id(nil, _size), do: {:ok, nil}
  defp optional_protobuf_id(<<>>, _size), do: {:ok, nil}

  defp optional_protobuf_id(value, size),
    do: if(valid_id?(value, size), do: {:ok, value}, else: :error)

  defp valid_id?(value, size),
    do: is_binary(value) and byte_size(value) == size and not all_zero?(value)

  defp all_zero?(value), do: value == :binary.copy(<<0>>, byte_size(value))

  defp maybe_fields(nil), do: %{}
  defp maybe_fields(bytes), do: fields!(bytes)
  defp values(fields, number), do: fields |> Map.get(number, []) |> Enum.reverse()
  defp first(fields, number), do: fields |> values(number) |> List.first()

  defp fields!(bytes), do: fields!(bytes, %{})
  defp fields!(<<>>, acc), do: acc

  defp fields!(bytes, acc) do
    {key, rest} = varint!(bytes)
    field = key >>> 3
    wire = key &&& 7
    {value, tail} = wire_value!(wire, rest)
    fields!(tail, Map.update(acc, field, [value], fn values -> [value | values] end))
  end

  defp wire_value!(0, bytes), do: varint!(bytes)
  defp wire_value!(1, <<value::binary-size(8), rest::binary>>), do: {value, rest}

  defp wire_value!(2, bytes) do
    {length, rest} = varint!(bytes)
    <<value::binary-size(^length), tail::binary>> = rest
    {value, tail}
  end

  defp wire_value!(5, <<value::binary-size(4), rest::binary>>), do: {value, rest}
  defp wire_value!(_wire, _bytes), do: raise(ArgumentError, "unsupported protobuf wire type")

  defp varint!(bytes), do: varint!(bytes, 0, 0)

  defp varint!(<<byte, rest::binary>>, shift, acc) when shift < 70 do
    value = acc ||| (byte &&& 0x7F) <<< shift
    if (byte &&& 0x80) == 0, do: {value, rest}, else: varint!(rest, shift + 7, value)
  end

  defp varint!(_bytes, _shift, _acc), do: raise(ArgumentError, "invalid protobuf varint")

  defp decode_double(<<value::little-float-size(64)>>), do: value
  defp decode_double(_invalid), do: nil

  defp fixed64(<<value::little-unsigned-size(64)>>), do: value
  defp fixed64(_invalid), do: nil

  defp protobuf_uint32(nil, default), do: default
  defp protobuf_uint32(value, _default) when is_integer(value), do: value
  defp protobuf_uint32(<<value::little-unsigned-size(32)>>, _default), do: value
  defp protobuf_uint32(_invalid, default), do: default

  defp field_bytes(number, value),
    do: encode_varint(number <<< 3 ||| 2) <> encode_varint(byte_size(value)) <> value

  defp field_varint(number, value), do: encode_varint(number <<< 3) <> encode_varint(value)

  defp encode_varint(value) when value < 128, do: <<value>>
  defp encode_varint(value), do: <<(value &&& 0x7F) ||| 0x80>> <> encode_varint(value >>> 7)
end
