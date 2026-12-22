defmodule Ixway.Bench.SystemOne do
  @moduledoc """
  System One ranking benchmark, isolated from provider latency and the proxy.
  Cold, warm, expired, unavailable, oversized and publication-pressure cases
  exercise the shipped strategy. The separate gateway ratchet measures the
  whole HTTP pipeline. This fixture does not qualify real judge throughput.
  """
  alias Ixway.Gateway.Intent
  alias Ixway.Gateway.Routing.Classifier.Ask
  alias Ixway.Gateway.Routing.SystemOne, as: Strategy
  alias Ixway.Gateway.Routing.SystemOne.Cache
  alias Ixway.Operator.SettingsCache
  alias Ixway.Routing.Intelligence.{Config, Statistics}

  @doc "Exercises ranking and publication under the isolated benchmark profile."
  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    old = :ets.lookup(SettingsCache.table(), Config.setting())

    profile =
      Config.with_defaults(%{
        "provider" => "endpoint",
        "model" => "bench-judge",
        "base_url" => "http://127.0.0.1"
      })

    :ets.insert(SettingsCache.table(), {Config.setting(), %{"value" => %{"bench" => profile}}})
    small = %{backend: "bench", model: "small"}
    large = %{backend: "bench", model: "large"}

    intent = %Intent{
      name: "ixway/bench-system-one",
      capability: :standard,
      targets: [large, small],
      mode: :enforce,
      pin: false
    }

    strategy_opts = [profile: "bench", purpose: "task"]
    body = %{"messages" => [%{"role" => "user", "content" => "Add two and two"}]}
    {:ok, ask} = Ask.from_body(body)

    key =
      Strategy.cache_key(
        "bench",
        "bench",
        intent.name,
        Strategy.generation(intent, strategy_opts, profile, "bench", intent.targets),
        Strategy.ask_hash(ask)
      )

    ctx = %{
      intent: intent,
      session_id: "bench",
      virtual_key_id: "bench",
      key_role: nil,
      parsed_body: body,
      request: %{},
      prices: fn -> %{} end,
      candidate_states: [
        %{"backend" => "bench", "model" => "small", "capability_class" => "standard"},
        %{"backend" => "bench", "model" => "large", "capability_class" => "frontier"}
      ]
    }

    run = fn context ->
      if opts[:regression], do: Process.sleep(20)
      Strategy.rank(context, intent.targets, strategy_opts)
    end

    try do
      Cache.reset()
      unavailable = sample(fn -> run.(ctx) end)
      Cache.ready(Process.whereis(Cache))
      cold = sample(fn -> run.(ctx) end)

      evidence = %{
        "task" => %{
          "evaluated_at_ms" => System.system_time(:millisecond),
          "order" => [1, "bench"],
          "answers" => %{
            Config.target_id(small) => %{"noul" => 0.99},
            Config.target_id(large) => %{"noul" => 0.1},
            "work_kind" => %{"choice" => "bounded"}
          }
        }
      }

      Cache.put(key, evidence)
      warm = sample(fn -> run.(ctx) end)
      {:ranked, [^small | _], %{fallback: nil}} = run.(ctx)

      heavy =
        put_in(
          body,
          ["messages"],
          body["messages"] ++
            [%{"role" => "assistant", "content" => String.duplicate("x", 400_000)}]
        )

      large_input = sample(fn -> run.(%{ctx | parsed_body: heavy}) end)

      oversized =
        sample(fn ->
          run.(%{ctx | parsed_body: Map.put(body, "extra", Enum.to_list(1..2100))})
        end)

      parallel =
        1..200
        |> Task.async_stream(fn _ -> timed(fn -> run.(ctx) end) end,
          max_concurrency: 20,
          ordered: false
        )
        |> Enum.map(fn {:ok, ms} -> ms end)
        |> Statistics.distribution()

      writer =
        Task.async(fn -> Enum.each(1..2000, fn n -> Cache.put({:pressure, n}, evidence) end) end)

      pressure = sample(fn -> run.(ctx) end)
      Task.await(writer)

      Cache.put(
        key,
        put_in(evidence, ["task", "order"], [2, "bench"])
        |> put_in(["task", "evaluated_at_ms"], 0)
      )

      expired = sample(fn -> run.(ctx) end)

      results = %{
        unavailable: unavailable,
        cold: cold,
        warm: warm,
        expired: expired,
        large_input: large_input,
        oversized: oversized,
        concurrent: parallel,
        publication_pressure: pressure
      }

      %{
        unit: "milliseconds",
        samples_per_case: 200,
        cases: results,
        gate: %{
          ceiling_p95_ms: 10.0,
          passed: Enum.all?(results, fn {_, stats} -> stats.p95 <= 10.0 end)
        },
        regression: opts[:regression] || false,
        scope:
          "Strategy ranking only; no SQL or inference. Host-bound safety ceiling. Publication pressure is cache writes, not provider or database load."
      }
    after
      Cache.reset()
      Cache.ready(Process.whereis(Cache))
      :ets.delete(SettingsCache.table(), Config.setting())
      Enum.each(old, &:ets.insert(SettingsCache.table(), &1))
    end
  end

  defp sample(fun), do: 1..200 |> Enum.map(fn _ -> timed(fun) end) |> Statistics.distribution()

  defp timed(fun) do
    {us, _} = :timer.tc(fun)
    us / 1000
  end
end
