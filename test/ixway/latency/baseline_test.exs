defmodule Ixway.Latency.BaselineTest do
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Registry, RollingLatency, SpeedEstimate}
  alias Ixway.Latency.Baseline

  @now ~U[2026-11-20 12:00:00Z]

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "baseline-cloud",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: "http://localhost:1",
          auth: :none,
          models: ["steady", "quiet", "drifting"]
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      SpeedEstimate.publish(%{})
      RollingLatency.publish(%{})
    end)

    :ok
  end

  defp bucket!(model, hours_ago, attrs, backend \\ "baseline-cloud") do
    start =
      @now
      |> DateTime.add(-hours_ago * 3600, :second)
      |> Map.merge(%{minute: 0, second: 0, microsecond: {0, 0}})

    row =
      Map.merge(
        %{
          bucket_start: DateTime.to_naive(start),
          resolved_model: model,
          backend_id: backend,
          requests: 1,
          last_inserted_at: DateTime.to_naive(start)
        },
        attrs
      )

    Repo.insert_all("ledger_rollups", [row])
  end

  defp stream(rows, first_byte_ms, tokens, seconds) do
    %{
      stream_speed_rows: rows,
      stream_first_byte_ms: first_byte_ms * rows,
      throughput_rows: rows,
      throughput_tokens: tokens,
      throughput_seconds: seconds
    }
  end

  test "recent hours outweigh old ones, but old evidence alone still reports its speed" do
    # 'drifting': fast now (300 tok/s), slow three weeks ago (100 tok/s).
    bucket!("drifting", 0, stream(10, 200.0, 3000, 10.0))
    bucket!("drifting", 21 * 24, stream(10, 900.0, 1000, 10.0))
    # 'quiet': only months-old traffic.
    bucket!("quiet", 90 * 24, stream(8, 400.0, 1600, 20.0))
    # Unregistered backends and buckets past the horizon are not read.
    bucket!("steady", 1, stream(9, 100.0, 900, 1.0), "gone-backend")
    bucket!("steady", 400 * 24, stream(9, 100.0, 900, 1.0))

    baselines = Baseline.refresh(@now)

    drifting = baselines[{"baseline-cloud", "drifting"}]
    # Three weeks is seven half-lives: the old bucket weighs 1/128.
    assert_in_delta drifting.output_tps.value, (3000 + 1000 / 128) / (10 + 10 / 128), 0.5
    assert drifting.output_tps.value > 295
    assert drifting.output_tps.samples == 20
    assert_in_delta drifting.output_tps.weight, 10 + 10 / 128, 0.01
    assert_in_delta drifting.ttft_ms.value, (2000 + 9000 / 128) / (10 + 10 / 128), 0.5

    quiet = baselines[{"baseline-cloud", "quiet"}]
    assert_in_delta quiet.output_tps.value, 80.0, 0.001
    assert quiet.output_tps.samples == 8
    assert quiet.output_tps.weight < 1.0e-6
    assert quiet.duration_ms == nil

    assert quiet.output_tps.newest_at ==
             DateTime.to_unix(~U[2026-08-22 12:00:00Z])

    refute Map.has_key?(baselines, {"gone-backend", "steady"})
    refute Map.has_key?(baselines, {"baseline-cloud", "steady"})

    assert %{output_tps: %{value: value}} = SpeedEstimate.baseline("baseline-cloud", "quiet")
    assert_in_delta value, 80.0, 0.001
  end

  test "an estimate takes the baseline when the rolling window is empty" do
    bucket!("quiet", 90 * 24, stream(8, 400.0, 1600, 20.0))
    Baseline.refresh(@now)

    estimate = SpeedEstimate.lookup("baseline-cloud", "quiet", %{}, DateTime.to_unix(@now))
    assert %{source: :baseline, baseline_samples: 8} = estimate.output_tps
    assert_in_delta estimate.output_tps.value, 80.0, 0.001
    assert %{source: :baseline} = estimate.ttft_ms
    assert %{value: nil, source: nil} = estimate.duration_ms
  end

  describe "resolve/4" do
    test "blends fresh samples with a baseline whose weight is capped" do
      base = %{value: 100.0, samples: 500, weight: 400.0, newest_at: 1}
      # k is capped at 20: 20 fresh samples move the estimate halfway.
      assert %{value: value, source: :blended, fresh_samples: 20} =
               SpeedEstimate.resolve(200.0, 20, base, 50)

      assert_in_delta value, 150.0, 0.001
    end

    test "a decayed baseline yields to fresh evidence" do
      base = %{value: 100.0, samples: 500, weight: 0.5, newest_at: 1}
      %{value: value} = SpeedEstimate.resolve(200.0, 10, base, nil)
      assert_in_delta value, (10 * 200 + 0.5 * 100) / 10.5, 0.001
    end

    test "falls through fresh, then declared, then unknown" do
      thin = %{value: 100.0, samples: 4, weight: 4.0, newest_at: 1}

      assert %{value: 200.0, source: :measured} = SpeedEstimate.resolve(200.0, 5, thin, 50)
      assert %{value: 50.0, source: :declared} = SpeedEstimate.resolve(200.0, 4, thin, 50)
      assert %{value: 50.0, source: :declared} = SpeedEstimate.resolve(nil, nil, nil, 50)
      assert %{value: nil, source: nil} = SpeedEstimate.resolve(nil, nil, nil, nil)
    end
  end
end
