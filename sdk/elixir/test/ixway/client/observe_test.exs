defmodule Ixway.Client.ObserveTest do
  use ExUnit.Case, async: false

  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  alias Ixway.Client.Observe

  setup do
    :otel_simple_processor.set_exporter(:otel_exporter_pid, self())

    :ok
  end

  test "starts a typed span without capturing content" do
    assert :answer =
             Observe.with_span(
               :tool,
               "lookup",
               fn ->
                 assert {:ok, trace_id} = Observe.current_trace_id()
                 assert byte_size(trace_id) == 32
                 :answer
               end,
               version: "2",
               attributes: %{"tool.name" => "search"}
             )

    assert_receive {:span, span}
    assert span(span, :name) == "lookup"
    assert attributes(span)["ixway.span.kind"] == "tool"
    assert attributes(span)["ixway.definition.version"] == "2"
    assert attributes(span)["tool.name"] == "search"
  end

  test "adds the workflow identity" do
    assert :ok = Observe.workflow("answer-ticket", "3", fn -> :ok end)
    assert_receive {:span, span}
    assert attributes(span)["ixway.workflow.name"] == "answer-ticket"
    assert attributes(span)["ixway.workflow.version"] == "3"
  end

  test "creates model headers and injects active W3C context" do
    Observe.with_span(:model, "model", fn ->
      headers =
        Observe.model_headers("support",
          environment: "production",
          workflow_version: "3",
          conversation_id: "ticket-42"
        )

      assert headers["x-ixway-application"] == "support"
      assert headers["x-ixway-environment"] == "production"
      assert headers["x-ixway-workflow-version"] == "3"
      assert headers["x-ixway-conversation-id"] == "ticket-42"
      assert String.starts_with?(headers["traceparent"], "00-")
    end)

    assert_receive {:span, _span}
  end

  test "records the gateway request ID on the active span" do
    Observe.with_span(:model, "model", fn ->
      assert :ok = Observe.record_gateway_response(%{"X-Ixway-Request-Id" => "request-1"})
    end)

    assert_receive {:span, span}
    assert attributes(span)["ixway.request.id"] == "request-1"
  end

  test "returns explicit absence outside a trace" do
    assert {:error, :no_active_span} = Observe.current_trace_id()
    assert :missing = Observe.record_gateway_response(%{})
  end

  test "rejects unsupported span kinds" do
    assert_raise ArgumentError, fn -> Observe.with_span(:database, "query", fn -> :ok end) end
  end

  defp attributes(span) do
    {:attributes, _count_limit, _value_length_limit, _dropped, values} =
      span(span, :attributes)

    values
  end

  test "model calls without a span carry only the application assertion" do
    assert Observe.model_headers("support") == %{"x-ixway-application" => "support"}
    assert :ok = Observe.flush()
  end
end
