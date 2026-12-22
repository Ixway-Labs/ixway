defmodule Ixway.Gateway.Routing.External.Client.HTTPTest do
  @moduledoc """
  Against `Req.Test` stubs — the `Extract.Backend.HTTP` idiom. Async false:
  the client reads its endpoint from application config, the suite's one
  global.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.External.Client.HTTP
  alias Ixway.Operator.Settings

  @config_key Ixway.Gateway.Routing.External

  setup do
    configure(base_url: "http://switchyard.test")
    on_exit(fn -> Application.delete_env(:ixway, @config_key) end)
    :ok
  end

  defp configure(overrides) do
    base = [req_options: [plug: {Req.Test, ExternalClientHTTPStub}]]
    Application.put_env(:ixway, @config_key, Keyword.merge(base, overrides))
  end

  test "posts the Codec-encoded envelope to <base_url>/v1/decision and decodes a 200" do
    parent = self()

    Req.Test.stub(ExternalClientHTTPStub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:request, conn, Jason.decode!(body)})

      Req.Test.json(conn, %{
        "selected" => %{
          "target" => "economy",
          "model" => "model/weak",
          "llm_client" => %{"format" => "openai_chat", "base_url" => "http://up"},
          "extra_body" => %{}
        },
        "fallbacks" => []
      })
    end)

    assert {:ok, decision} = HTTP.decide(:openai_chat, %{"model" => "route-id"}, [])
    assert decision.selected.target == "economy"

    assert_received {:request, conn, body}
    assert conn.request_path == "/v1/decision"

    assert body == %{
             "input_format" => "openai_chat",
             "request" => %{"model" => "route-id"}
           }
  end

  test "a non-200 status maps to {:error, {:status, code}}" do
    Req.Test.stub(ExternalClientHTTPStub, fn conn -> Plug.Conn.send_resp(conn, 503, "down") end)
    assert {:error, {:status, 503}} = HTTP.decide(:openai_chat, %{}, [])
  end

  test "a well-formed but non-decision body fails closed through Codec, not a crash" do
    Req.Test.stub(ExternalClientHTTPStub, fn conn ->
      Req.Test.json(conn, ["not", "a", "decision"])
    end)

    assert {:error, _reason} = HTTP.decide(:openai_chat, %{}, [])
  end

  test "a transport error (unreachable router) maps to {:error, reason}" do
    Req.Test.stub(ExternalClientHTTPStub, fn conn ->
      Req.Test.transport_error(conn, :econnrefused)
    end)

    assert {:error, %Req.TransportError{reason: :econnrefused}} =
             HTTP.decide(:openai_chat, %{}, [])
  end

  test "a timeout maps to {:error, reason} rather than raising" do
    Req.Test.stub(ExternalClientHTTPStub, fn conn -> Req.Test.transport_error(conn, :timeout) end)
    assert {:error, %Req.TransportError{reason: :timeout}} = HTTP.decide(:openai_chat, %{}, [])
  end

  test "no base_url configured fails closed without attempting a call" do
    configure([])
    assert {:error, :not_configured} = HTTP.decide(:openai_chat, %{}, [])
  end

  # `timeout_ms/1` is a side-channel Req option that never surfaces through
  # `decide/3`'s own return value, so it is asserted directly (`@doc false`,
  # like `Ixway.Shape.Sessions.sweep_at/2`'s testability exception).
  describe "timeout_ms/1" do
    test "defaults to 2s inline and 10s advisory, with no opt and no setting" do
      assert HTTP.timeout_ms([]) == 2_000
      assert HTTP.timeout_ms(call: :inline) == 2_000
      assert HTTP.timeout_ms(call: :advisory) == 10_000
    end

    test "an explicit :receive_timeout opt wins over the call-mode default" do
      assert HTTP.timeout_ms(receive_timeout: 42) == 42
      assert HTTP.timeout_ms(call: :advisory, receive_timeout: 42) == 42
    end

    test "an operator's inline setting overrides the compiled default" do
      System.put_env("IXWAY_ROUTING_EXTERNAL_TIMEOUT_INLINE_MS", "777")
      on_exit(fn -> System.delete_env("IXWAY_ROUTING_EXTERNAL_TIMEOUT_INLINE_MS") end)

      assert {:ok, %{value: 777, source: :environment}} =
               Settings.resolve("routing.external.timeout_inline_ms")

      assert HTTP.timeout_ms(call: :inline) == 777
      # Setting one call mode never leaks into the other.
      assert HTTP.timeout_ms(call: :advisory) == 10_000
    end

    test "an operator's advisory setting overrides the compiled default" do
      System.put_env("IXWAY_ROUTING_EXTERNAL_TIMEOUT_ADVISORY_MS", "999")
      on_exit(fn -> System.delete_env("IXWAY_ROUTING_EXTERNAL_TIMEOUT_ADVISORY_MS") end)

      assert HTTP.timeout_ms(call: :advisory) == 999
      assert HTTP.timeout_ms(call: :inline) == 2_000
    end
  end
end
