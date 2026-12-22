defmodule Ixway.Gateway.Routing.LiveSpeedTest do
  @moduledoc """
  Live's speed objectives rank on `SpeedEstimate`: the rolling window, the
  recency-weighted history, then declared Model specs. A candidate with no
  speed from any of them declines the whole ranking to declared order.
  """
  use Ixway.DataCase, async: false

  alias Ixway.Gateway.{Registry, RollingLatency, SpeedEstimate}
  alias Ixway.Gateway.Routing.Live
  alias Ixway.Operator.{Settings, SettingsCache}
  alias Ixway.Routing.Readiness

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "speed-cloud",
          dialect: :openai_chat,
          engine: :cloud,
          base_url: "http://localhost:1",
          auth: :none,
          models: ["quick-start", "fast-stream", "declared-only", "unknown"]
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
      SettingsCache.delete("routing.profiles")
    end)

    newest = System.system_time(:second) - 90 * 86_400

    # History only (no traffic in months): quick to start, slow to generate.
    SpeedEstimate.publish(%{
      {"speed-cloud", "quick-start"} => baseline(200.0, 40.0, newest),
      {"speed-cloud", "fast-stream"} => baseline(1_500.0, 250.0, newest)
    })

    :ok
  end

  defp baseline(ttft, tps, newest) do
    %{
      ttft_ms: %{value: ttft, samples: 500, weight: 0.01, newest_at: newest},
      output_tps: %{value: tps, samples: 500, weight: 0.01, newest_at: newest},
      duration_ms: nil
    }
  end

  defp target(model), do: %{backend: "speed-cloud", model: model}

  defp context(request \\ %{}),
    do: %{request: request, constraints: %{}, prices: fn -> %{} end}

  test "throughput ranks the fastest output first, from history alone" do
    candidates = [target("quick-start"), target("fast-stream")]

    assert {:ranked, [%{model: "fast-stream"}, %{model: "quick-start"}], record} =
             Live.rank(context(), candidates, objective: "throughput")

    assert record.verdict == "throughput"
    [first | _] = record.scores
    assert first["output_tps_source"] == "baseline"
    assert first["baseline_samples"] == 500

    # The recorded facts replay to the same order after a JSON round trip.
    recorded = Jason.decode!(Jason.encode!(record))

    assert {:ranked, [%{model: "fast-stream"} | _], _} =
             Live.replay(recorded, context(), candidates, objective: "throughput")
  end

  test "completion trades first-byte time against output rate by expected length" do
    candidates = [target("quick-start"), target("fast-stream")]

    # 100 tokens: 1,500 + 400 ms beats 200 + 2,500 ms.
    assert {:ranked, [%{model: "fast-stream"} | _], short} =
             Live.rank(context(%{max_output_tokens: 100}), candidates, objective: "completion")

    assert Enum.map(short.scores, & &1["expected_output_tokens"]) == [100, 100]

    # 20 tokens: 200 + 500 ms beats 1,500 + 80 ms.
    assert {:ranked, [%{model: "quick-start"} | _], _} =
             Live.rank(context(%{max_output_tokens: 20}), candidates, objective: "completion")

    # No cap assumes 1,024 tokens; a huge cap is held to 4,096.
    assert Live.expected_output_tokens(nil) == 1_024
    assert Live.expected_output_tokens(0) == 1_024
    assert Live.expected_output_tokens(64_000) == 4_096
  end

  test "a declared speed stands in for a model never measured" do
    {:ok, _} =
      Settings.put("routing.profiles", %{
        "speed-cloud/declared-only" => %{
          "ttft_ms" => 100,
          "output_tps" => 500,
          "source_ref" => "bench/test"
        }
      })

    candidates = [target("fast-stream"), target("declared-only")]

    assert {:ranked, [%{model: "declared-only"} | _], record} =
             Live.rank(context(), candidates, objective: "throughput")

    assert hd(record.scores)["output_tps_source"] == "declared"
  end

  test "one model with no speed at all declines to declared order" do
    candidates = [target("fast-stream"), target("unknown")]
    assert :fallback = Live.rank(context(), candidates, objective: "throughput")
    assert :fallback = Live.rank(context(), candidates, objective: "completion")
  end

  test "a model over the first-token target sorts last whatever its rate" do
    candidates = [target("quick-start"), target("fast-stream")]
    slow_start = %{request: %{}, constraints: %{slo_ms: 1_000}, prices: fn -> %{} end}

    assert {:ranked, [%{model: "quick-start"}, %{model: "fast-stream"}], _} =
             Live.rank(slow_start, candidates, objective: "throughput")
  end

  test "the objectives validate" do
    for objective <- ~w(latency cost throughput completion),
        do: assert(:ok = Live.validate_opts(objective: objective))

    assert {:error, _} = Live.validate_opts(objective: "fastest")
  end

  describe "readiness" do
    defp profile(models) do
      %{
        "name" => "ixway/speed",
        "targets" => Enum.map(models, &%{"backend" => "speed-cloud", "model" => &1})
      }
    end

    test "speed objectives are ready on history, and note when it is old" do
      result =
        Readiness.check(
          Live,
          %{"objective" => "throughput"},
          profile(~w(quick-start fast-stream))
        )

      assert result.status == :ready
      assert [%{code: :stale_speed_evidence, text: text}] = result.notes
      assert text =~ "2 models rank on output rates measured more than 30 days ago"
    end

    test "a model with no speed at all cannot decide" do
      result =
        Readiness.check(Live, %{"objective" => "completion"}, profile(~w(fast-stream unknown)))

      assert result.status == :cannot_decide
      assert [%{code: :no_speed_evidence, text: text}] = result.reasons
      assert text =~ "1 of 2 models has no measured or declared output rate and first-byte time"
    end

    test "the latency objective still needs fresh samples" do
      result =
        Readiness.check(Live, %{"objective" => "latency"}, profile(~w(quick-start fast-stream)))

      assert Enum.map(result.reasons, & &1.code) == [:no_latency_samples]
    end
  end
end
