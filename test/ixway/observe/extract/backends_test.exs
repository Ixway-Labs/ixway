defmodule Ixway.Observe.Extract.BackendsTest do
  use ExUnit.Case, async: false
  alias Ixway.Ask.Client.Gateway, as: AskGateway
  alias Ixway.Observe.Extract.Backend.{Anthropic, HTTP, OpenAI, Self, SelfClassification}
  alias Ixway.Observe.Extract.Prompt
  alias Lemieux.Providers.Scripted

  setup do
    original = Application.get_env(:ixway, Ixway.Observe.Extract)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Observe.Extract, original || []) end)
    :ok
  end

  defp configure(provider, opts \\ []) do
    Application.put_env(
      :ixway,
      Ixway.Observe.Extract,
      Keyword.merge(
        [model: "test-model", base_url: "http://127.0.0.1:1", provider: provider],
        opts
      )
    )
  end

  test "turn, call, and session extraction all execute tool-free Lemieux requests" do
    for backend <- [Anthropic, OpenAI, Self],
        {function, instructions} <- [
          {:label_turn, Prompt.instructions()},
          {:label_call, Prompt.call_instructions()},
          {:label_session, Prompt.session_instructions()}
        ] do
      provider = Scripted.new([Scripted.complete(~s({"summary":"done"}))])
      configure(provider)
      assert {:ok, %{label: %{"summary" => "done"}}} = apply(backend, function, ["digest"])
      assert [request] = Scripted.requests(provider)
      assert request.tools == []
      assert request.system == instructions
      assert Enum.any?(request.entries, &(&1.type == :user and &1.payload["text"] == "digest"))
    end
  end

  test "unparseable labels fail and never cause an unbounded repair loop" do
    provider = Scripted.new([Scripted.complete("not JSON"), Scripted.complete("never")])
    configure(provider)
    assert {:error, :unparseable_label} = Anthropic.label_turn("digest")
    assert length(Scripted.requests(provider)) == 1
  end

  test "extraction options build a real native request and decode its streamed label" do
    server =
      start_supervised!(
        {Bandit,
         plug: {Ixway.AgentHTTPStub, owner: self(), reply: ~s({"summary":"done"})},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    Application.put_env(:ixway, Ixway.Observe.Extract,
      model: "claude-sonnet-4-20250514",
      base_url: "http://127.0.0.1:#{port}",
      thinking: false
    )

    assert {:ok, %{label: %{"summary" => "done"}}} = Anthropic.label_turn("digest")
    assert_receive {:agent_http_request, _headers, body}
    assert body["temperature"] == 0.0
    assert body["thinking"] == %{"type" => "disabled"}
    assert body["stream"]
  end

  test "thinking remains an explicit three-state input to the native provider" do
    for backend <- [Anthropic, OpenAI], thinking <- [nil, false, true] do
      provider = Scripted.new([Scripted.complete("{}")])
      configure(provider, thinking: thinking)
      assert {:ok, _} = backend.label_call("digest")
      assert [request] = Scripted.requests(provider)

      case {backend, thinking} do
        {OpenAI, false} ->
          assert request.params[:reasoning_effort] == "none"

        {Anthropic, false} ->
          assert request.params[:provider_options][:thinking] == %{type: "disabled"}

        {Anthropic, true} ->
          assert request.params[:provider_options][:thinking] == %{type: "enabled"}

        _ ->
          refute Keyword.has_key?(request.params, :reasoning_effort)
      end
    end
  end

  test "rate limiting preserves Oban's existing retry-after vocabulary" do
    provider = Scripted.new([Scripted.http_error(429, headers: %{"retry-after" => ["17"]})])
    configure(provider)
    assert {:error, {:rate_limited, 17}} = Anthropic.label_turn("digest")
  end

  test "transport and overload failures preserve the worker's snooze inputs" do
    assert {:error, {:status, 529}} = HTTP.inference_error(%{reason: %{status: 529}})
    error = %Req.TransportError{reason: :econnrefused}
    assert {:error, ^error} = HTTP.inference_error(%{reason: error})
  end

  test "backend identities and same-node role credentials remain stable" do
    configure(Scripted.new([]))
    assert Self.id() == "self"
    assert OpenAI.id() == "openai:http://127.0.0.1:1"
    assert Anthropic.id() == "anthropic:http://127.0.0.1:1"
    assert {"x-ixway-internal-role", "extraction"} in Self.auth_headers()
  end

  # A release's public URL is a proxy's host, and a call through it reaches
  # the gateway from a non-loopback peer that `InternalAuth` refuses. So the
  # loopback dials this node's own listener, never `Endpoint.url/0` — and
  # over IPv4 for a release's `::` bind, since Finch cannot dial `[::1]`.
  test "the loopback defaults to the local listener, not the public URL" do
    previous = Application.fetch_env!(:ixway, IxwayWeb.Endpoint)

    changed =
      Keyword.merge(previous,
        url: [host: "ixway.example", port: 443, scheme: "https"],
        http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4_321]
      )

    Application.put_env(:ixway, IxwayWeb.Endpoint, changed)
    IxwayWeb.Endpoint.config_change([{IxwayWeb.Endpoint, changed}], [])

    on_exit(fn ->
      Application.put_env(:ixway, IxwayWeb.Endpoint, previous)
      IxwayWeb.Endpoint.config_change([{IxwayWeb.Endpoint, previous}], [])
    end)

    configure(Scripted.new([]))
    assert Self.loopback_url() == "http://127.0.0.1:4321"
    assert Self.labeling_url() == "http://127.0.0.1:4321"

    configure(Scripted.new([]), gateway_url: "http://127.0.0.1:4999")
    assert Self.loopback_url() == "http://127.0.0.1:4999"
    assert Self.labeling_url() == "http://127.0.0.1:4999"
  end

  describe "a labeling gateway elsewhere (extract.gateway_url)" do
    setup do
      on_exit(fn -> System.delete_env("IXWAY_EXTRACT_GATEWAY_URL") end)

      server =
        start_supervised!(
          {Bandit,
           plug: {Ixway.AgentHTTPStub, owner: self(), reply: ~s({"summary":"done"})},
           port: 0,
           ip: {127, 0, 0, 1}}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      remote = "http://127.0.0.1:#{port}"
      System.put_env("IXWAY_EXTRACT_GATEWAY_URL", remote <> "/")
      %{remote: remote}
    end

    test "labeling and the ladder's escalation go there, with that gateway's keys", %{
      remote: remote
    } do
      Application.put_env(:ixway, Ixway.Observe.Extract,
        model: "claude-haiku-4-5",
        gateway_key: "remote-extraction-key",
        classification_key: "remote-classification-key"
      )

      assert Self.labeling_url() == remote

      assert {:ok, %{label: %{"summary" => "done"}}} = Self.label_turn("digest")
      assert_receive {:agent_http_request, headers, _body}
      assert {"x-ixway-key", "remote-extraction-key"} in headers
      refute List.keymember?(headers, "x-ixway-internal-role", 0)
      refute List.keymember?(headers, "x-ixway-internal-token", 0)

      assert {:ok, %{label: %{"summary" => "done"}}} = SelfClassification.label_turn("digest")
      assert_receive {:agent_http_request, headers, _body}
      assert {"x-ixway-key", "remote-classification-key"} in headers
      refute List.keymember?(headers, "x-ixway-internal-role", 0)
    end

    test "Ask keeps this node's own listener", %{remote: remote} do
      configure(Scripted.new([]), gateway_url: "http://127.0.0.1:4999")

      assert AskGateway.url() == "http://127.0.0.1:4999/v1/chat/completions"
      refute String.starts_with?(AskGateway.url(), remote)
    end

    test "with no gateway credential, nothing presents the per-boot assertion" do
      configure(Scripted.new([]))

      assert Self.auth_headers() == []
      assert SelfClassification.auth_headers() == []
    end
  end

  # OpenAI-compatible base URLs carry the `/v1` (the SDK/Ollama convention);
  # Anthropic-dialect base URLs are bare hosts and the client appends
  # `/v1/messages` (this repo's gateway-backend convention).
  #
  # Over a real socket rather than a `Req.Test` plug since ADR-0119: this
  # backend is native now, and a native request streams through Finch, which
  # no Req stub sits in front of. What the fixtures buy for the change is the
  # endpoint, the encoding and the response the engine actually answers with.
  defp configure_openai(overrides, stub \\ []) do
    server =
      start_supervised!(
        {Bandit,
         plug: {Ixway.AgentHTTPStub, Keyword.merge([owner: self(), dialect: :openai], stub)},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    base = [base_url: "http://127.0.0.1:#{port}/v1", model: "qwen3:4b"]
    Application.put_env(:ixway, Ixway.Observe.Extract, Keyword.merge(base, overrides))
    port
  end

  defp label_json do
    Jason.encode!(%{
      "summary" => "fixed the flaky test",
      "activity" => "fix",
      "domain" => "software",
      "keywords" => ["flaky-test"],
      "work_products" => []
    })
  end

  describe "OpenAI-compatible client" do
    test "labels through chat completions: pinned endpoint, shape, auth, and the digest" do
      configure_openai([backend: :openai, api_key: "sk-test"],
        reply: label_json(),
        resolved_model: "served-model"
      )

      # The served model is the gateway's own disclosure, never inferred from
      # the model asked for — so it can differ, and here it does.
      assert {:ok, %{label: label, model_id: "served-model"}} = OpenAI.label_turn("digest bytes")
      assert label["summary"] == "fixed the flaky test"

      # The pin, not the catalogue: `qwen3:4b` is in nobody's catalogue, and
      # an unpinned route is free to answer that with the Responses API.
      assert_receive {:agent_http_path, "/v1/chat/completions"}
      assert_receive {:agent_http_request, headers, body}
      assert {"authorization", "Bearer sk-test"} in headers
      assert body["model"] == "qwen3:4b"
      assert body["response_format"] == %{"type" => "json_object"}
      assert body["temperature"] == 0.0

      assert [%{"role" => "system"}, %{"role" => "user", "content" => "digest bytes"}] =
               body["messages"]
    end

    test "no api_key sends no authorization header — a local engine needs none" do
      configure_openai([backend: :openai], reply: label_json())

      assert {:ok, _labeled} = OpenAI.label_turn("digest")
      assert_receive {:agent_http_request, headers, _body}
      refute List.keyfind(headers, "authorization", 0)
      refute List.keyfind(headers, "x-api-key", 0)
    end

    test "an endpoint that discloses no resolved model is recorded as the model asked for" do
      configure_openai([backend: :openai], reply: label_json(), resolved_model: false)

      assert {:ok, %{model_id: "qwen3:4b"}} = OpenAI.label_turn("digest")
    end

    test "a 429 maps to rate_limited with the retry-after" do
      configure_openai([backend: :openai], status: 429)

      assert {:error, {:rate_limited, 17}} = OpenAI.label_turn("digest")
    end

    test "prose with no JSON object is unparseable, never a crash" do
      configure_openai([backend: :openai], reply: "sorry, I cannot label this")

      assert {:error, :unparseable_label} = OpenAI.label_turn("digest")
    end

    test "the backend id names the endpoint — part of the row's unit of measurement" do
      port = configure_openai(backend: :openai)

      assert OpenAI.id() == "openai:http://127.0.0.1:#{port}/v1"
    end

    test "label_call swaps in the call-tier instructions, same wire otherwise" do
      configure_openai([backend: :openai], reply: ~s({"summary": "ran the failing test"}))

      assert {:ok, %{label: %{"summary" => "ran the failing test"}}} =
               OpenAI.label_call("call digest bytes")

      assert_receive {:agent_http_request, _headers, body}

      assert [%{"role" => "system", "content" => system}, %{"content" => "call digest bytes"}] =
               body["messages"]

      assert system == Prompt.call_instructions()
    end
  end
end
