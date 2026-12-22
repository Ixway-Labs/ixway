defmodule Ixway.Gateway.TraceContextTest do
  use ExUnit.Case, async: true

  alias Ixway.Gateway.TraceContext

  test "parses a valid version-00 context into binary identity" do
    assert {:ok, context} =
             TraceContext.parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")

    assert Base.encode16(context.trace_id, case: :lower) ==
             "4bf92f3577b34da6a3ce929d0e0e4736"

    assert Base.encode16(context.parent_span_id, case: :lower) == "00f067aa0ba902b7"
    assert context.flags == 1
    assert context.sampled
  end

  test "rejects malformed and forbidden all-zero identities without raising" do
    assert TraceContext.parse(nil) == :absent
    assert TraceContext.parse("garbage") == {:error, :invalid_traceparent}

    assert TraceContext.parse("00-00000000000000000000000000000000-00f067aa0ba902b7-01") ==
             {:error, :invalid_traceparent}

    assert TraceContext.parse("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01") ==
             {:error, :invalid_traceparent}

    assert TraceContext.parse("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01") ==
             {:error, :invalid_traceparent}

    invalid_utf8 =
      <<"00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b", 0xFF, "-01">>

    assert TraceContext.parse(invalid_utf8) == {:error, :invalid_traceparent}
  end

  test "hashes only bounded tracestate" do
    assert byte_size(TraceContext.tracestate_hash("vendor=value")) == 32
    assert TraceContext.tracestate_hash(:binary.copy("x", 513)) == nil
  end
end
