defmodule Ixway.Gateway.Routing.Classifier.Client.LoopbackTest do
  @moduledoc """
  Against `Req.Test` stubs — the `External.Client.HTTP` idiom. Async false:
  the client reads its endpoint from application config, the suite's one
  global.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.Classifier.{Ask, Document}
  alias Ixway.Gateway.Routing.Classifier.Client.Loopback

  @config_key Ixway.Gateway.Routing.Classifier

  @ask %Ask{opening: "port the lexer", latest: "now add a test"}

  setup do
    Application.put_env(:ixway, @config_key,
      gateway_url: "http://127.0.0.1:4002",
      req_options: [plug: {Req.Test, ClassifierLoopbackStub}]
    )

    on_exit(fn -> Application.delete_env(:ixway, @config_key) end)

    %{
      opts: [
        model: "judge-model",
        prompt: %{text: "forecast it", revision: Document.revision("forecast it"), path: "p"},
        card: %{text: "the card", revision: Document.revision("the card"), path: "c"},
        timeout_ms: 2_000
      ]
    }
  end

  describe "build_body/2" do
    test "names the judge model explicitly and never an intent", %{opts: opts} do
      assert {:ok, body} = Loopback.build_body(@ask, opts)
      assert body["model"] == "judge-model"
    end

    test "puts the prompt in the system slot and the card in the user turn", %{opts: opts} do
      assert {:ok, body} = Loopback.build_body(@ask, opts)
      assert body["system"] == "forecast it"

      assert [%{"role" => "user", "content" => content}] = body["messages"]
      assert content =~ "the card"
      assert content =~ "port the lexer"
      assert content =~ "now add a test"
    end

    test "refuses to build without a judge model or either document", %{opts: opts} do
      assert {:error, {:missing_option, :model}} =
               Loopback.build_body(@ask, Keyword.delete(opts, :model))

      assert {:error, {:missing_option, :card}} =
               Loopback.build_body(@ask, Keyword.delete(opts, :card))
    end
  end

  describe "forecast/2" do
    test "posts to the gateway's own /v1/messages on the internal routing role", %{opts: opts} do
      parent = self()

      Req.Test.stub(ClassifierLoopbackStub, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:request, conn, Jason.decode!(body)})

        Req.Test.json(conn, %{
          "content" => [%{"type" => "text", "text" => ~s({"p_solve": 0.8, "crux": "small"})}]
        })
      end)

      assert {:ok, %{p_solve: 0.8, crux: "small"}} = Loopback.forecast(@ask, opts)

      assert_receive {:request, conn, body}
      assert conn.request_path == "/v1/messages"
      assert body["model"] == "judge-model"
      assert Plug.Conn.get_req_header(conn, "x-ixway-internal-role") == ["routing"]
      assert [token] = Plug.Conn.get_req_header(conn, "x-ixway-internal-token")
      assert byte_size(token) > 0
    end

    test "an answer that is not a forecast fails closed", %{opts: opts} do
      Req.Test.stub(ClassifierLoopbackStub, fn conn ->
        Req.Test.json(conn, %{"content" => [%{"type" => "text", "text" => "use the big one"}]})
      end)

      assert {:error, :unparseable_forecast} = Loopback.forecast(@ask, opts)
    end

    test "a non-200 is an error, never a raise", %{opts: opts} do
      Req.Test.stub(ClassifierLoopbackStub, fn conn ->
        Plug.Conn.send_resp(conn, 429, "slow down")
      end)

      assert {:error, {:status, 429}} = Loopback.forecast(@ask, opts)
    end

    test "a transport failure is an error, never a raise", %{opts: opts} do
      Req.Test.stub(ClassifierLoopbackStub, fn conn ->
        Req.Test.transport_error(conn, :timeout)
      end)

      assert {:error, {:transport, _reason}} = Loopback.forecast(@ask, opts)
    end

    test "an unconfigured judge model never reaches the socket", %{opts: opts} do
      Req.Test.stub(ClassifierLoopbackStub, fn _conn ->
        flunk("the client posted without a judge model")
      end)

      assert {:error, {:missing_option, :model}} =
               Loopback.forecast(@ask, Keyword.delete(opts, :model))
    end
  end

  test "the local HTTP listener is the fallback when the operator points nowhere" do
    Application.put_env(:ixway, @config_key, req_options: [])

    port = IxwayWeb.Endpoint.config(:http)[:port]
    assert Loopback.gateway_url() == "http://127.0.0.1:#{port}"
  end

  test "the local HTTP listener uses its explicit bind address" do
    put_endpoint_config(http: [ip: {192, 0, 2, 10}, port: 4_321])
    Application.put_env(:ixway, @config_key, req_options: [])

    assert Loopback.gateway_url() == "http://192.0.2.10:4321"
  end

  test "a dual-stack `::` listener is dialed over IPv4 loopback" do
    put_endpoint_config(http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4_321])
    Application.put_env(:ixway, @config_key, req_options: [])

    assert Loopback.gateway_url() == "http://127.0.0.1:4321"
  end

  test "an HTTPS-only listener dials locally with the endpoint hostname for TLS" do
    put_endpoint_config(
      http: nil,
      https: [ip: {127, 0, 0, 1}, port: 4_443],
      url: [host: "judge.local"]
    )

    Application.put_env(:ixway, @config_key, req_options: [])

    assert Loopback.gateway_url() == "https://127.0.0.1:4443"

    request_opts = Loopback.request_options(model: "judge")
    assert get_in(request_opts, [:finch, :conn_opts, :hostname]) == "judge.local"
  end

  test "a configured gateway URL must resolve locally" do
    Application.put_env(:ixway, @config_key, gateway_url: "https://ixway.example")

    assert {:error, message} = Loopback.validate_config()
    assert message =~ "must use a loopback host"
    assert_raise ArgumentError, ~r/must use a loopback host/, fn -> Loopback.gateway_url() end
  end

  test "the call timeout bounds receive, pool checkout and connect", %{opts: opts} do
    request_opts = Loopback.request_options(Keyword.put(opts, :timeout_ms, 731))

    assert request_opts[:request_timeout] == 731
    assert request_opts[:receive_timeout] == 731
    assert request_opts[:finch][:pool_timeout] == 731
    assert get_in(request_opts, [:finch, :conn_opts, :transport_opts, :timeout]) == 731
  end

  test "explicit Req options can override individual timeout bounds", %{opts: opts} do
    Application.put_env(:ixway, @config_key,
      gateway_url: "http://127.0.0.1:4002",
      req_options: [
        finch: [pool_timeout: 911, conn_opts: [transport_opts: [timeout: 912]]]
      ]
    )

    request_opts = Loopback.request_options(Keyword.put(opts, :timeout_ms, 731))

    assert request_opts[:receive_timeout] == 731
    assert request_opts[:finch][:pool_timeout] == 911
    assert get_in(request_opts, [:finch, :conn_opts, :transport_opts, :timeout]) == 912
  end

  defp put_endpoint_config(overrides) do
    previous = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)
    changed = Keyword.merge(previous, overrides)

    Application.put_env(:ixway, IxwayWeb.Endpoint, changed)
    IxwayWeb.Endpoint.config_change([{IxwayWeb.Endpoint, changed}], [])

    on_exit(fn ->
      Application.put_env(:ixway, IxwayWeb.Endpoint, previous)
      IxwayWeb.Endpoint.config_change([{IxwayWeb.Endpoint, previous}], [])
    end)
  end
end
