defmodule Ixway.Agents.InferenceTest do
  use ExUnit.Case, async: false
  alias Ixway.Agents
  alias Ixway.Agents.Inference
  alias Ixway.Observe.Extract.Backend.HTTP
  alias Lemieux.Providers.Scripted

  test "single-call evaluations execute a real Lemieux session and have no tools" do
    provider = Scripted.new([Scripted.complete(~s({"verdict":"adequate"}))])

    assert {:ok, %{text: text}} =
             Inference.run("judge", "answer", model: "judge", provider: provider)

    assert text == ~s({"verdict":"adequate"})
    assert [request] = Scripted.requests(provider)
    assert request.tools == []
    assert request.system == "judge"
    assert_no_sessions()
  end

  test "native provider streams through HTTP and preserves the gateway request identity" do
    pid =
      start_supervised!(
        {Bandit, plug: {Ixway.AgentHTTPStub, owner: self()}, port: 0, ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)

    assert {:ok, result} =
             Inference.run("judge", "answer",
               model: "claude-sonnet-4-20250514",
               base_url: "http://127.0.0.1:#{port}",
               headers: [{"x-ixway-internal-role", "routing"}],
               timeout_ms: 5_000
             )

    assert result.text == "hello"
    assert result.request_id == "00000000-0000-4000-8000-000000000001"
    assert_receive {:agent_http_request, headers, body}
    assert {"x-ixway-internal-role", "routing"} in headers
    assert body["model"] == "claude-sonnet-4-20250514"
    assert body["stream"] == true
    assert body["tools"] in [nil, []]
  end

  test "one-shot tool hallucinations cannot cause additional model requests" do
    provider =
      Scripted.new([
        Scripted.tool_call("1", "bash", %{"command" => "never"}),
        Scripted.complete("never")
      ])

    assert {:error, _} = Inference.run("judge", "answer", model: "judge", provider: provider)
    assert length(Scripted.requests(provider)) == 1
  end

  test "timeout cancels the provider and destroys the temporary session" do
    owner = self()

    provider =
      Scripted.new([
        fn _ ->
          send(owner, {:provider_task, self()})
          [{:delay, 10_000}, {:done, :stop}]
        end
      ])

    assert {:error, :timeout} =
             Agents.run("hello", provider: provider, model: "test", timeout_ms: 50)

    assert_receive {:provider_task, pid}
    refute Process.alive?(pid)
    assert_no_sessions()
  end

  test "caller death cancels its native session and provider task" do
    owner = self()

    caller =
      spawn(fn ->
        provider =
          Scripted.new([
            fn _ ->
              send(owner, {:running_provider, self()})
              [{:delay, 10_000}, {:done, :stop}]
            end
          ])

        Agents.run("hello", provider: provider, model: "test")
      end)

    assert_receive {:running_provider, provider_task}
    ref = Process.monitor(provider_task)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^provider_task, _}, 1_000
  end

  test "headless prompts cannot expand a local file reference" do
    path = Path.join(System.tmp_dir!(), "ixway-agent-#{Ecto.UUID.generate()}")
    File.write!(path, "PRIVATE_SENTINEL")
    on_exit(fn -> File.rm(path) end)
    provider = Scripted.new([Scripted.complete("ok")])
    assert {:ok, _} = Inference.run("judge", "@#{path}", model: "test", provider: provider)
    assert [request] = Scripted.requests(provider)
    refute inspect(request.entries) =~ "PRIVATE_SENTINEL"
  end

  test "native requests preserve dialect auth and explicit thinking configuration" do
    for {dialect, model} <- [{:anthropic, "claude-sonnet-4-20250514"}, {:openai, "gpt-5"}],
        key <- [nil, "test-provider-key"] do
      server =
        start_supervised!(
          {Bandit,
           plug: {Ixway.AgentHTTPStub, owner: self(), dialect: dialect},
           port: 0,
           ip: {127, 0, 0, 1}},
          id: {dialect, key}
        )

      {:ok, {_address, port}} = ThousandIsland.listener_info(server)
      base = "http://127.0.0.1:#{port}" <> if(dialect == :openai, do: "/v1", else: "")

      params =
        if dialect == :anthropic,
          do: [max_tokens: 64, provider_options: [thinking: %{type: "disabled"}]],
          else: [max_tokens: 64, response_format: %{type: "json_object"}]

      assert {:ok, %{text: "hello"}} =
               Inference.run("judge", "answer",
                 dialect: dialect,
                 model: model,
                 base_url: base,
                 api_key: key,
                 wire_protocol: if(dialect == :openai, do: "openai_chat"),
                 params: params,
                 timeout_ms: 5_000
               )

      # `gpt-5`'s catalogue entry prefers the Responses API. The pin is what
      # keeps a Chat Completions gateway from being sent `/v1/responses`.
      assert_receive {:agent_http_path, path}

      assert path ==
               if(dialect == :openai, do: "/v1/chat/completions", else: "/v1/messages")

      assert_receive {:agent_http_request, headers, body}
      auth = Map.new(headers)

      if key do
        assert (auth["x-api-key"] || auth["authorization"]) in [key, "Bearer " <> key]
      else
        refute auth["x-api-key"]
        refute auth["authorization"]
      end

      if dialect == :anthropic, do: assert(body["thinking"] == %{"type" => "disabled"})
      if dialect == :openai, do: assert(body["response_format"] == %{"type" => "json_object"})
    end
  end

  test "concurrent inferences each keep the identity of the response they got" do
    stubs =
      for id <- ["first", "second"] do
        server =
          start_supervised!(
            {Bandit,
             plug:
               {Ixway.AgentHTTPStub,
                owner: self(), request_id: id, resolved_model: "served-" <> id},
             port: 0,
             ip: {127, 0, 0, 1}},
            id: id
          )

        {:ok, {_address, port}} = ThousandIsland.listener_info(server)
        {id, port}
      end

    results =
      stubs
      |> Enum.map(fn {id, port} ->
        Task.async(fn ->
          {id,
           Inference.run("judge", "answer",
             model: "claude-sonnet-4-20250514",
             base_url: "http://127.0.0.1:#{port}",
             timeout_ms: 5_000
           )}
        end)
      end)
      |> Task.await_many(10_000)

    # The identities used to come from a global `[:finch, :recv, :stop]`
    # handler keyed by a private request field; they come from the native
    # provider's own event now, so this is the fixture that says two
    # in-flight requests cannot read each other's response (ADR-0119).
    for {id, result} <- results do
      assert {:ok, %{request_id: ^id, model_id: model}} = result
      assert model == "served-" <> id
    end
  end

  test "a refused request still discloses the gateway identity that refused it" do
    server =
      start_supervised!(
        {Bandit,
         plug: {Ixway.AgentHTTPStub, owner: self(), status: 429, request_id: "refused-judge"},
         port: 0,
         ip: {127, 0, 0, 1}}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    assert {:error, %{request_id: "refused-judge"} = failure} =
             Inference.run("judge", "answer",
               model: "claude-sonnet-4-20250514",
               base_url: "http://127.0.0.1:#{port}",
               timeout_ms: 5_000
             )

    assert {:error, {:rate_limited, 17}} = HTTP.inference_error(failure)
  end

  test "a request that never reached a response claims no identity" do
    assert {:error, %{request_id: nil}} =
             Inference.run("judge", "answer",
               model: "claude-sonnet-4-20250514",
               base_url: "http://127.0.0.1:1",
               timeout_ms: 5_000
             )
  end

  test "a real transport failure retains extraction's snooze classification" do
    assert {:error, reason} =
             Inference.run("judge", "answer",
               model: "claude-sonnet-4-20250514",
               base_url: "http://127.0.0.1:1",
               timeout_ms: 5_000
             )

    assert {:error, %Req.TransportError{reason: :econnrefused}} = HTTP.inference_error(reason)
  end

  # The supervised child is stopped synchronously; Registry removes its
  # entry when it handles the process monitor. Keep the empty-session
  # condition strict while allowing that separate cleanup to finish.
  defp assert_no_sessions do
    assert_no_sessions_until(System.monotonic_time(:millisecond) + 1_000)
  end

  defp assert_no_sessions_until(deadline) do
    sessions = Lemieux.sessions(Ixway.Agents.Supervisor)

    cond do
      sessions == [] ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        Process.sleep(10)
        assert_no_sessions_until(deadline)

      true ->
        flunk("temporary sessions remained registered after one second")
    end
  end
end
