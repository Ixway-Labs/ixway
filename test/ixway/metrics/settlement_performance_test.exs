defmodule Ixway.Metrics.SettlementPerformanceTest do
  use Ixway.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ixway.Bench.StubProvider
  alias Ixway.Gateway.{Keys, Registry, RoutingDecision}
  alias Ixway.{ManagementCluster, Metrics, Observe, OpenAIStubProvider}
  alias Ixway.Observe.{Envelope, Pipeline, Progress, Writer}
  alias IxwayWeb.Plugs.Gateway

  @prefix "ixway_gateway_performance_v1_"
  @requested ~U[2026-08-02 12:00:00Z]

  setup do
    Observe.sync()
    Metrics.reset()
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  test "native and translated provider streams record canonical output after relay" do
    native = StubProvider.start(notify: self())
    openai = OpenAIStubProvider.start(notify: self())
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        backend("native", native, :anthropic, :cloud, "claude-native"),
        backend("translate", openai, :openai_chat, :vllm, "llama-3.1-8b")
      ],
      aliases: [],
      baseline: nil
    )

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    Registry.reload()
    {:ok, _key, token} = Keys.create_key(%{name: "settlement-performance"})
    Keys.warm_cache()

    assert %{status: 200} = stream_request(token, "claude-native")
    assert_receive {:stub_hit, "happy-stream", _request}
    assert %{status: 200} = stream_request(token, "llama-3.1-8b")
    assert_receive {:openai_stub_hit, "happy-stream", _request}

    Observe.sync()

    assert sample("prepared_streams_total", "passthrough") == 1
    assert sample("prepared_streams_total", "req_llm") == 1
    assert sample("upstream_first_byte_samples_total", "passthrough") == 1
    assert is_nil(sample("upstream_first_byte_samples_total", "req_llm"))
    assert sample("generation_output_tokens_total", "passthrough") == 89
    assert sample("generation_output_tokens_total", "req_llm") == 9
    assert sample("generation_samples_total", "passthrough") == 1
    assert sample("generation_samples_total", "req_llm") == 1
    assert sample("generation_seconds_total", "passthrough") > 0
    assert sample("generation_seconds_total", "req_llm") > 0
  end

  test "sums unequal observations and does not count a writer batch replay" do
    a = prepare(envelope(1, 10, 1, 1))
    b = prepare(envelope(2, 60, 2, 3))

    assert sample("upstream_first_byte_seconds_total") == 3
    assert sample("upstream_first_byte_samples_total") == 2
    assert sample("generation_output_tokens_total") == 70
    assert sample("generation_seconds_total") == 4
    assert sample("generation_samples_total") == 2
    assert sample("generation_output_tokens_total") / sample("generation_seconds_total") == 17.5

    for _attempt <- 1..2 do
      Enum.each([a, b], fn _settlement -> Progress.accept() end)
      assert :ok = Writer.commit([a, b])
    end

    assert sample("generation_samples_total") == 2
  end

  test "preserves preparation coverage when measurements or provider usage are missing" do
    assert is_nil(sample("prepared_total"))
    valid = envelope(1, 10, 1, 2)

    measurements = [
      %{valid | usage_override: %{"output_tokens" => nil}},
      %{valid | usage_override: %{"output_tokens" => 10, "usage_complete" => false}},
      %{valid | usage_override: %{"output_tokens" => 0}},
      %{valid | interrupted: true},
      %{valid | status: :upstream_error},
      %{valid | response_body: StubProvider.mid_stream_error()},
      %{valid | first_byte_at: DateTime.add(valid.upstream_started_at, -1)},
      %{valid | first_byte_at: nil},
      %{valid | request_body: ~s({"model":"fixture","max_tokens":1,"stream":true})},
      %{valid | session: %{request_body_shed: true}, request_body: nil},
      %{valid | routing_decision: %RoutingDecision{semantic_cache: %{verdict: :exact_hit}}}
    ]

    Enum.each(measurements, &prepare/1)

    assert sample("prepared_total") == length(measurements)
    assert sample("prepared_streams_total") == length(measurements)
    assert sample("upstream_first_byte_samples_total") == 3
    assert is_nil(sample("generation_samples_total"))
    assert is_nil(sample("generation_seconds_total"))
    assert is_nil(sample("generation_output_tokens_total"))
  end

  @tag :distributed
  @tag timeout: 120_000
  test "two serving boots contribute separate cumulative totals and one can reset" do
    [a, b] = ManagementCluster.start!()

    for {peer, envelope} <- [{a, envelope(1, 10, 1, 1)}, {b, envelope(2, 60, 2, 3)}] do
      :erpc.call(peer, Pipeline, :handle_message, [:default, message(envelope), %{}])
    end

    totals = Enum.map([a, b], &:erpc.call(&1, Metrics, :snapshot, []))

    tokens =
      Enum.sum(Enum.map(totals, &value(&1, "generation_output_tokens_total", "passthrough")))

    seconds = Enum.sum(Enum.map(totals, &value(&1, "generation_seconds_total", "passthrough")))
    assert tokens / seconds == 17.5

    assert :ok = :erpc.call(a, Metrics, :reset, [])
    snapshot = :erpc.call(a, Metrics, :snapshot, [])
    assert is_nil(value(snapshot, "prepared_total", "passthrough"))
    assert is_nil(value(snapshot, "generation_seconds_total", "passthrough"))
    other_boot = :erpc.call(b, Metrics, :snapshot, [])
    assert value(other_boot, "generation_output_tokens_total", "passthrough") == 60
    assert value(other_boot, "generation_seconds_total", "passthrough") == 3
  end

  defp backend(id, url, dialect, engine, model),
    do: %{id: id, base_url: url, dialect: dialect, engine: engine, auth: :none, models: [model]}

  defp stream_request(token, model) do
    conn(:post, "/v1/messages", request_body(model))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-api-key", token)
    |> put_req_header("anthropic-version", "2023-06-01")
    |> Gateway.call([])
  end

  defp request_body(model) do
    Jason.encode!(%{
      "model" => model,
      "max_tokens" => 100,
      "messages" => [%{"role" => "user", "content" => "hello"}],
      "stream" => true
    })
  end

  defp envelope(offset, tokens, first_byte_seconds, seconds) do
    requested = DateTime.add(@requested, offset, :second)
    dispatch = DateTime.add(requested, 1, :millisecond)
    first_byte = DateTime.add(dispatch, first_byte_seconds, :second)

    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested,
      upstream_started_at: dispatch,
      first_byte_at: first_byte,
      completed_at: DateTime.add(first_byte, seconds, :second),
      request_body: request_body("fixture"),
      response_body: StubProvider.happy_sse(),
      usage_override: %{"input_tokens" => 12, "output_tokens" => tokens},
      egress_path: :passthrough,
      status: :ok,
      http_status: 200,
      stream: true
    }
  end

  defp message(envelope) do
    %Broadway.Message{data: envelope, acknowledger: {Broadway.NoopAcknowledger, nil, nil}}
  end

  defp prepare(envelope), do: Pipeline.handle_message(:default, message(envelope), %{}).data

  defp sample(suffix, path \\ "passthrough"), do: value(Metrics.snapshot(), suffix, path)

  defp value(snapshot, suffix, path) do
    name = @prefix <> suffix

    Enum.find_value(snapshot, fn series ->
      if series.name == name and series.labels == [egress_path: path], do: series.value
    end)
  end
end
