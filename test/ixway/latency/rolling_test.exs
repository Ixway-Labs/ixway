defmodule Ixway.Latency.RollingTest do
  use Ixway.DataCase, async: false
  alias Ixway.Gateway.{Registry, RollingLatency}
  alias Ixway.Gateway.Routing.Live
  alias Ixway.Latency.Rolling
  alias Ixway.Observe.RequestRecord

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "rolling-cloud",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: "http://localhost:1",
          auth: :none,
          models: ["fast", "slow"]
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      RollingLatency.publish(%{})
    end)

    :ok
  end

  test "durable window excludes failures, separates models and modes, and expires" do
    now = DateTime.utc_now()
    for n <- 1..5, do: insert_sample(now, "fast", true, 100, n)
    for n <- 6..10, do: insert_sample(now, "slow", true, 500, n)
    insert_sample(now, "fast", false, 2000, 11)
    insert_sample(now, "fast", true, 1, 12, status: "error", http_status: 500)
    insert_sample(DateTime.add(now, -1000), "fast", true, 9000, 13)

    insert_sample(now, "fast", true, 0, 14,
      routing_decision: %{"semantic_cache" => %{"verdict" => "exact_hit"}}
    )

    insert_sample(now, "fast", true, 0, 15, request_subclass: "probe")
    snapshot = Rolling.refresh(now)
    stats = snapshot[{"rolling-cloud", "fast", true}]
    assert stats.samples == 5
    assert stats.excluded == 1
    assert_in_delta stats.ttft_ms, 100, 0.01
    assert_in_delta stats.duration_ms, 1100, 0.01
    assert_in_delta stats.output_tps, 100, 0.01
    assert snapshot[{"rolling-cloud", "fast", false}].output_tps == nil
    assert {:ok, _} = RollingLatency.lookup("rolling-cloud", "fast", true)
    assert :unknown = RollingLatency.lookup("rolling-cloud", "fast", false)

    assert :unknown =
             RollingLatency.lookup("rolling-cloud", "fast", true, DateTime.to_unix(now) + 121)

    candidates = [
      %{backend: "rolling-cloud", model: "slow"},
      %{backend: "rolling-cloud", model: "fast"}
    ]

    context = %{request: %{stream: true}, constraints: %{}, prices: fn -> %{} end}
    assert {:ranked, [fast, _], replay} = Live.rank(context, candidates, [])
    assert fast.model == "fast"

    assert {:ranked, [^fast, _], _} =
             Live.replay(Jason.decode!(Jason.encode!(replay)), context, candidates, [])

    assert :fallback = Live.rank(context, candidates, objective: "cost")
    RollingLatency.publish(%{})
    assert :fallback = Live.rank(context, candidates, [])
    assert Rolling.refresh(now)[{"rolling-cloud", "fast", true}].samples == 5
  end

  defp insert_sample(now, model, stream, latency, n, extra \\ []) do
    upstream = DateTime.add(now, -10, :second)
    first = DateTime.add(upstream, latency, :millisecond)

    attrs = %{
      backend_id: "rolling-cloud",
      resolved_model: model,
      requested_model: model,
      stream: stream,
      status: "ok",
      http_status: 200,
      interrupted: false,
      requested_at: DateTime.add(upstream, -5000, :millisecond),
      upstream_started_at: upstream,
      first_byte_at: first,
      completed_at: DateTime.add(first, 1, :second),
      usage: %{"output_tokens" => 100},
      inserted_at: now,
      idempotency_key: :crypto.hash(:sha256, "rolling-#{n}"),
      chain_id: "rolling",
      chain_seq: n,
      row_hash: :crypto.hash(:sha256, "row-#{n}"),
      hash_version: 1
    }

    record = Repo.insert!(struct(RequestRecord, Map.merge(attrs, Map.new(extra))))

    if subclass = extra[:request_subclass] do
      Repo.query!("UPDATE gateway_requests SET request_subclass = $1 WHERE id = $2", [
        subclass,
        Ecto.UUID.dump!(record.id)
      ])
    end

    record
  end
end
