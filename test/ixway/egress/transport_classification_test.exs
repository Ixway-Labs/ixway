defmodule Ixway.Egress.TransportClassificationTest do
  use ExUnit.Case, async: true

  alias Ixway.Egress

  # Finch reraises a NimblePool checkout timeout as a bare RuntimeError with
  # this message (deps/finch/lib/finch/http1/pool.ex) — there is no structured
  # exception to match, so the classifier keys on the prefix. If this test
  # starts failing after a Finch upgrade, the message changed and the
  # classifier must follow, or pool saturation goes back to being treated as
  # backend failure.
  @finch_checkout %RuntimeError{
    message:
      "Finch was unable to provide a connection within the timeout due to excess queuing " <>
        "for connections. Consider adjusting the pool size, count, timeout or reducing the " <>
        "rate of requests if it is possible that the downstream service is unable to keep up " <>
        "with the current rate.\n"
  }

  test "a Finch checkout timeout classifies as pool saturation" do
    assert Egress.classify_transport_error(@finch_checkout) ==
             {:pool_saturated, @finch_checkout}
  end

  test "a checkout timeout wrapped by an exit or task failure still classifies" do
    assert {:pool_saturated, _} = Egress.classify_transport_error({:exit, @finch_checkout})

    assert {:pool_saturated, _} =
             Egress.classify_transport_error({:http_task_failed, {@finch_checkout, []}})
  end

  test "ReqLLM's pool_not_available transport reason classifies" do
    assert {:pool_saturated, _} =
             Egress.classify_transport_error(%Mint.TransportError{reason: :pool_not_available})
  end

  # ReqLLM's streaming path wraps every start failure before returning it
  # (deps/req_llm/lib/req_llm/streaming.ex), so the translated path presented
  # saturation in a shape the classifier did not look inside — and the
  # spurious cooldown came back for backends that were still serving.
  test "a checkout timeout wrapped by ReqLLM's streaming failure still classifies" do
    assert {:pool_saturated, _} =
             Egress.classify_transport_error({:http_streaming_failed, @finch_checkout})

    assert {:pool_saturated, _} =
             Egress.classify_transport_error(
               {:http_streaming_failed,
                {:provider_build_failed, %Mint.TransportError{reason: :pool_not_available}}}
             )
  end

  test "a Codex cyber policy rejection stays a provider refusal through stream wrappers" do
    event =
      Jason.encode!(%{
        "type" => "error",
        "sequence_number" => 3,
        "error" => %{
          "code" => "cyber_policy",
          "type" => "invalid_request",
          "message" => "This content was flagged for possible cybersecurity risk."
        }
      })

    rejection = %RuntimeError{message: "Codex error: " <> event}
    wrapped = {:http_streaming_failed, {{rejection, []}, {:gen_server_call, :stream}}}

    assert Egress.classify_transport_error(wrapped) ==
             {:provider_rejected, :cyber_policy}
  end

  test "a Codex server overload stays capacity pressure through stream wrappers" do
    event =
      Jason.encode!(%{
        "type" => "error",
        "sequence_number" => 2,
        "error" => %{
          "code" => "server_is_overloaded",
          "type" => "service_unavailable_error",
          "message" => "Our servers are currently overloaded. Please try again later."
        }
      })

    overload = %RuntimeError{message: "Codex error: " <> event}
    wrapped = {:http_streaming_failed, {{overload, []}, {:gen_server_call, :stream}}}

    assert Egress.classify_transport_error(wrapped) ==
             {:provider_overloaded, :server_is_overloaded}
  end

  test "the legacy Codex plain-text cybersecurity refusal stays a nonretryable rejection" do
    message =
      "This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request."

    assert Egress.classify_transport_error(message) == {:provider_rejected, :cyber_policy}

    assert Egress.classify_transport_error({:http_streaming_failed, message}) ==
             {:provider_rejected, :cyber_policy}

    assert Egress.classify_transport_error("connection reset by peer") ==
             "connection reset by peer"
  end

  test "genuine transport failures pass through unchanged" do
    refused = %Mint.TransportError{reason: :econnrefused}
    assert Egress.classify_transport_error(refused) == refused

    other_runtime = %RuntimeError{message: "something else entirely"}
    assert Egress.classify_transport_error(other_runtime) == other_runtime

    assert Egress.classify_transport_error({:exit, :shutdown}) == {:exit, :shutdown}

    # A provider build failure that is *not* saturation must stay itself, so
    # the plug can tell "never reached the wire" from "the pool was full".
    build_failed =
      {:http_streaming_failed,
       {:provider_build_failed, %ReqLLM.Error.API.Request{reason: "OAuth mode requires ..."}}}

    assert Egress.classify_transport_error(build_failed) == build_failed
  end
end
