defmodule Ixway.Execution.OTLPTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Ixway.Execution.OTLP

  @trace_id Base.decode16!("4bf92f3577b34da6a3ce929d0e0e4736", case: :lower)
  @span_id Base.decode16!("00f067aa0ba902b7", case: :lower)
  @parent_id Base.decode16!("b7ad6b7169203331", case: :lower)
  @start 1_787_424_000_000_000_000
  @finish @start + 25_000_000

  test "normalizes OTLP proto-JSON and separates content-bearing attributes" do
    body =
      Jason.encode!(%{
        "resourceSpans" => [
          %{
            "schemaUrl" => "https://opentelemetry.io/schemas/1.42.0",
            "resource" => %{
              "attributes" => [
                kv("service.name", %{"stringValue" => "fixture-agent"}),
                kv("service.version", %{"stringValue" => "v2"})
              ]
            },
            "scopeSpans" => [
              %{
                "scope" => %{"name" => "fixture", "version" => "1.0"},
                "spans" => [json_span()]
              }
            ]
          }
        ]
      })

    assert {:ok, [span], 0} = OTLP.decode("application/json", body)
    assert span.trace_id == @trace_id
    assert span.span_id == @span_id
    assert span.parent_span_id == @parent_id
    assert span.application_name == "fixture-agent"
    assert span.release == "v2"
    assert span.kind == "model"
    assert span.sampled

    {structural, content} = OTLP.split_attributes(span.attributes)
    assert structural["ixway.workflow.name"] == "answer-ticket"
    refute Map.has_key?(structural, "gen_ai.input.messages")
    assert content["gen_ai.input.messages"]["bytes"] > 0
    refute inspect(content) =~ "customer secret"
  end

  test "decodes the equivalent binary protobuf transport" do
    event =
      field_fixed64(1, @start + 5_000_000) <>
        field_bytes(2, "lemieux.provider.first_delta") <>
        field_bytes(3, protobuf_kv("lemieux.duration_ms", 5)) <>
        field_varint(4, 1)

    span =
      field_bytes(1, @trace_id) <>
        field_bytes(2, @span_id) <>
        field_bytes(4, @parent_id) <>
        field_bytes(5, "model-call") <>
        field_varint(6, 3) <>
        field_fixed64(7, @start) <>
        field_fixed64(8, @finish) <>
        field_bytes(9, protobuf_kv("ixway.span.kind", "model")) <>
        field_bytes(11, event) <>
        field_varint(12, 2) <>
        field_fixed32(16, 1)

    resource = field_bytes(1, protobuf_kv("service.name", "fixture-agent"))
    scope = field_bytes(1, "fixture") <> field_bytes(2, "1.0")
    scope_spans = field_bytes(1, scope) <> field_bytes(2, span)
    resource_spans = field_bytes(1, resource) <> field_bytes(2, scope_spans)
    body = field_bytes(1, resource_spans)

    assert {:ok, [decoded], 0} = OTLP.decode("application/x-protobuf", body)
    assert decoded.trace_id == @trace_id
    assert decoded.span_id == @span_id
    assert decoded.application_name == "fixture-agent"
    assert decoded.kind == "model"
    assert [decoded_event] = decoded.events
    assert decoded_event.name == "lemieux.provider.first_delta"
    assert decoded_event.attributes["lemieux.duration_ms"] == 5
    assert decoded_event.dropped_attributes_count == 1
    assert decoded.dropped_events_count == 2
    assert decoded.sampled
    assert decoded.started_at < decoded.ended_at
  end

  test "returns protocol-shaped partial success responses" do
    assert {"application/json", json} = OTLP.encode_response("application/json", 2, "limited")
    assert Jason.decode!(json)["partialSuccess"]["rejectedSpans"] == "2"

    assert {"application/x-protobuf", protobuf} =
             OTLP.encode_response("application/x-protobuf", 2, "limited")

    assert protobuf != <<>>
  end

  test "rejects one malformed span without discarding valid siblings" do
    malformed = Map.put(json_span(), "parentSpanId", "not-a-span-id")

    body =
      Jason.encode!(%{
        "resourceSpans" => [
          %{
            "resource" => %{"attributes" => []},
            "scopeSpans" => [%{"spans" => [json_span(), malformed]}]
          }
        ]
      })

    assert {:ok, [_valid], 1} = OTLP.decode("application/json", body)
  end

  test "bounds proto-JSON span events and counts malformed and overflow events" do
    valid_event = %{
      "timeUnixNano" => Integer.to_string(@start + 1_000),
      "name" => "lemieux.provider.request",
      "attributes" => [
        kv("lemieux.outcome", %{"stringValue" => "completed"}),
        kv("authorization", %{"stringValue" => "must-not-survive"}),
        kv("exception.message", %{"stringValue" => "content-only"})
      ],
      "droppedAttributesCount" => 3
    }

    events = [Map.delete(valid_event, "name") | List.duplicate(valid_event, 129)]

    body =
      Jason.encode!(%{
        "resourceSpans" => [
          %{
            "resource" => %{"attributes" => []},
            "scopeSpans" => [
              %{
                "scope" => %{"name" => "lemieux"},
                "spans" => [Map.put(json_span(), "events", events)]
              }
            ]
          }
        ]
      })

    assert {:ok, [span], 0} = OTLP.decode("application/json", body)
    assert length(span.events) == 127
    assert span.dropped_events_count == 3
    assert Enum.all?(span.events, &(&1.name == "lemieux.provider.request"))

    {structural, content} =
      span.events |> hd() |> Map.fetch!(:attributes) |> OTLP.partition_attributes()

    assert structural == %{"lemieux.outcome" => "completed"}
    assert content == %{"exception.message" => "content-only"}
    refute inspect({structural, content}) =~ "must-not-survive"
  end

  test "JSON and protobuf agree on nested values and only retain a digest of bytes" do
    secret = "private-binary"
    encoded = Base.encode64(secret)
    expected = :crypto.hash(:sha256, secret) |> Base.encode16(case: :lower)
    ratio = %{"doubleValue" => 2.5}
    blob = %{"bytesValue" => encoded}
    nested = %{"kvlistValue" => %{"values" => [kv("raw", blob)]}}

    json =
      OTLP.json_attribute_map([
        nil,
        kv("dimensions", %{"arrayValue" => %{"values" => [ratio, nested]}}),
        kv("future", %{"futureValue" => 5})
      ])

    double = field_fixed64(4, 0x4004000000000000)
    inner = field_bytes(1, "raw") <> field_bytes(2, field_bytes(7, secret))
    fields = field_bytes(1, double) <> field_bytes(1, field_bytes(6, field_bytes(1, inner)))

    proto =
      OTLP.protobuf_key_values([
        <<>>,
        field_bytes(1, "dimensions") <> field_bytes(2, field_bytes(5, fields)),
        field_bytes(1, "future") <> field_bytes(2, field_bytes(8, "unknown"))
      ])

    assert proto == json

    assert json == %{
             "dimensions" => [2.5, %{"raw" => %{"bytes_sha256" => expected}}],
             "future" => nil
           }

    refute Jason.encode!(json) =~ secret
    refute Jason.encode!(json) =~ encoded
  end

  test "a binary root span retains valid links and counts malformed events and siblings" do
    link =
      field_bytes(1, @trace_id) <>
        field_bytes(2, @parent_id) <> field_bytes(4, protobuf_kv("retry", 2))

    span =
      field_bytes(1, @trace_id) <>
        field_bytes(2, @span_id) <>
        field_bytes(5, "linked") <>
        field_fixed64(7, @start) <>
        field_fixed64(8, @finish) <>
        field_bytes(11, <<>>) <>
        field_bytes(13, link) <> field_bytes(13, <<>>) <> field_varint(16, 1)

    siblings = field_bytes(2, span) <> field_bytes(2, field_bytes(5, "missing-ids"))
    body = field_bytes(1, field_bytes(2, siblings))
    assert {:ok, [decoded], 1} = OTLP.decode("application/x-protobuf", body)
    assert is_nil(decoded.parent_span_id)
    assert decoded.events == []
    assert decoded.dropped_events_count == 1
    assert decoded.sampled

    assert [%{trace_id: @trace_id, span_id: @parent_id, attributes: %{"retry" => 2}}] =
             decoded.links
  end

  test "JSON export preserves structural value types and loaded parentage without fetching events" do
    attrs = %{"nested" => %{"numbers" => [false, 1, 2.75]}}

    span = %Ixway.Execution.Span{
      trace_id: @trace_id,
      span_id: @span_id,
      parent_span_id: @parent_id,
      name: "record",
      attributes: attrs,
      resource: %{},
      started_at: DateTime.from_unix!(@start, :nanosecond),
      ended_at: DateTime.from_unix!(@finish, :nanosecond)
    }

    for events <- [nil, span.events] do
      body = OTLP.export_payload(%{span | events: events}) |> Jason.encode!()
      assert {:ok, [decoded], 0} = OTLP.decode("application/json", body)
      assert decoded.parent_span_id == @parent_id
      assert decoded.attributes == attrs
      assert decoded.events == []
    end
  end

  test "malformed envelopes are rejected and individually invalid span times stay local" do
    assert {:error, :unsupported_content_type} = OTLP.decode("text/plain", "")
    assert {:error, :invalid_payload} = OTLP.decode("application/json", ~s({"resourceSpans":1}))
    assert {:error, :invalid_payload} = OTLP.decode("application/x-protobuf", <<15>>)
    assert {:error, :invalid_payload} = OTLP.decode("application/x-protobuf", <<128>>)

    invalid =
      Enum.map(
        ["3ms", -1, 1.5, 9_999_999_999_999_999_999_999],
        &Map.put(json_span(), "startTimeUnixNano", &1)
      )

    valid = Map.put(json_span(), "events", [nil])

    body =
      Jason.encode!(%{"resourceSpans" => [%{"scopeSpans" => [%{"spans" => [valid | invalid]}]}]})

    assert {:ok, [decoded], 4} = OTLP.decode("application/json", body)
    assert decoded.dropped_events_count == 1

    {_, bytes} = OTLP.encode_response("application/x-protobuf", 300, "limited")
    response = bytes |> OTLP.wire_fields() |> OTLP.wire_first(1) |> OTLP.wire_fields()
    assert OTLP.wire_first(response, 1) == 300
  end

  defp json_span do
    %{
      "traceId" => Base.encode16(@trace_id, case: :lower),
      "spanId" => Base.encode16(@span_id, case: :lower),
      "parentSpanId" => Base.encode16(@parent_id, case: :lower),
      "name" => "model-call",
      "kind" => 3,
      "startTimeUnixNano" => Integer.to_string(@start),
      "endTimeUnixNano" => Integer.to_string(@finish),
      "flags" => 1,
      "attributes" => [
        kv("ixway.workflow.name", %{"stringValue" => "answer-ticket"}),
        kv("ixway.span.kind", %{"stringValue" => "model"}),
        kv("gen_ai.input.messages", %{"stringValue" => "customer secret"})
      ]
    }
  end

  defp kv(key, value), do: %{"key" => key, "value" => value}

  defp protobuf_kv(key, value) when is_binary(value) do
    field_bytes(1, key) <> field_bytes(2, field_bytes(1, value))
  end

  defp protobuf_kv(key, value) when is_integer(value) do
    field_bytes(1, key) <> field_bytes(2, field_varint(3, value))
  end

  defp field_bytes(number, value),
    do: varint(number <<< 3 ||| 2) <> varint(byte_size(value)) <> value

  defp field_varint(number, value), do: varint(number <<< 3) <> varint(value)
  defp field_fixed64(number, value), do: varint(number <<< 3 ||| 1) <> <<value::little-64>>
  defp field_fixed32(number, value), do: varint(number <<< 3 ||| 5) <> <<value::little-32>>
  defp varint(value) when value < 128, do: <<value>>
  defp varint(value), do: <<(value &&& 0x7F) ||| 0x80>> <> varint(value >>> 7)
end
