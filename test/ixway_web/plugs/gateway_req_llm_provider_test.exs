defmodule IxwayWeb.Plugs.GatewayReqLLMProviderTest do
  @moduledoc """
  A provider-native gateway proof: provider-qualified Gemini requests enter on
  the Anthropic wire, travel through ReqLLM's Google transport, and return on
  the client's Anthropic wire. The stub speaks no OpenAI compatibility API, so
  a hard-coded `:openai` provider cannot make these tests pass.
  """

  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Dialect.SSE
  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.GoogleStubProvider
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias IxwayWeb.Plugs.Gateway

  @logical_model "google:gemini-2.5-flash"

  setup do
    on_exit(fn -> Observe.sync() end)

    google = GoogleStubProvider.start(notify: self())
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "google-native",
          provider: :google,
          engine: :cloud,
          base_url: google,
          auth: {:api_key, "google-test-key"},
          provider_options: [google_auth_header: true],
          models: ["gemini-2.5-flash"],
          priority: 10
        }
      ],
      aliases: [],
      baseline: nil,
      raw_capture: false
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    {:ok, _key, token} = Keys.create_key(%{name: "google-#{System.unique_integer([:positive])}"})
    %{token: token}
  end

  defp messages(token, opts) do
    session = "google-session-#{System.unique_integer([:positive])}"

    body =
      Jason.encode!(%{
        "model" => @logical_model,
        "max_tokens" => 64,
        "messages" => [%{"role" => "user", "content" => "Say hello"}],
        "stream" => Keyword.get(opts, :stream, false)
      })

    conn =
      conn(:post, "/v1/messages", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-api-key", token)
      |> put_req_header("x-ixway-session-id", session)
      |> Gateway.call([])

    {conn, session}
  end

  test "routes a provider-qualified model over Google's native non-stream wire", %{token: token} do
    {conn, session} = messages(token, [])

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["content"] == [%{"type" => "text", "text" => "Hello"}]

    assert_receive {:google_stub_hit, hit}
    assert hit.path == "/models/gemini-2.5-flash:generateContent"
    assert {"x-goog-api-key", "google-test-key"} in hit.headers
    refute hit.query =~ "google-test-key"

    upstream = Jason.decode!(hit.body)

    assert get_in(upstream, ["contents", Access.at(0), "parts", Access.at(0), "text"]) ==
             "Say hello"

    Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == ^session)
    assert row.requested_model == @logical_model
    assert row.resolved_model == "gemini-2.5-flash"
    assert row.backend_id == "google-native"
    assert row.egress_path == "req_llm"
  end

  test "model discovery publishes provider-qualified and compatible bare ids", %{token: token} do
    conn =
      conn(:get, "/v1/models")
      |> put_req_header("x-api-key", token)
      |> Gateway.call([])

    assert conn.status == 200
    entries = Jason.decode!(conn.resp_body)["data"]

    qualified = Enum.find(entries, &(&1["id"] == @logical_model))
    bare = Enum.find(entries, &(&1["id"] == "gemini-2.5-flash"))

    assert qualified["owned_by"] == "google-native"
    assert qualified["ixway_provider"] == "google"
    assert bare["ixway_provider"] == "google"
    assert qualified["ixway_model_kind"] == "concrete"

    assert qualified["ixway_ingress_dialects"] == [
             "anthropic",
             "openai_chat",
             "responses",
             "gemini"
           ]

    assert bare["ixway_ingress_dialects"] == ["anthropic", "openai_chat", "responses", "gemini"]
    assert qualified["ixway_resilience"]["mid_stream_failover"] == false

    assert qualified["ixway_capabilities"]["completion"]["status"] in ~w(supported unsupported partial unknown)
  end

  test "streams Google's native events back as a complete Anthropic stream", %{token: token} do
    {conn, _session} = messages(token, stream: true)

    assert conn.status == 200
    events = SSE.parse_json(conn.resp_body)
    assert List.first(events).json["type"] == "message_start"
    assert List.last(events).json["type"] == "message_stop"

    text =
      for %{json: %{"type" => "content_block_delta", "delta" => %{"text" => text}}} <- events,
          into: "",
          do: text

    assert text == "Hello"

    assert_receive {:google_stub_hit, hit}
    assert hit.path == "/models/gemini-2.5-flash:streamGenerateContent"
    assert {"x-goog-api-key", "google-test-key"} in hit.headers
  end
end
