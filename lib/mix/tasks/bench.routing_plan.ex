defmodule Mix.Tasks.Bench.RoutingPlan do
  @shortdoc "Gates compiled-plan lookup plus uncontended capacity admission (component benchmark)"
  @moduledoc """
  `MIX_ENV=test mix bench.routing_plan [--dynamic] [--windows 600] [--regression stall]` measures the
  economic strategy and configured dispatch lease together, with two declared
  candidates, 32 compiled buckets per price interval and 20 concurrent callers. It asserts the
  moved dispatch head before measuring, so a silent fallback cannot pass.
  The p95 component ceiling is 500 microseconds. `stall` injects a 2ms delay
  into the measured call to demonstrate a red gate. This is not HTTP TTFT,
  a whole-gateway overhead claim, or a loaded queue throughput benchmark;
  run `mix bench.overhead --check` alongside it for the existing HTTP lanes.
  `--codex` includes scoped quota admission from a synthetic managed account;
  it never reads a real login or calls an upstream. This is still a component
  gate, not a Codex HTTP or refresh-latency measurement.
  """
  use Mix.Task
  alias Ixway.Gateway.{CodexAccounts, Dispatch, Intent}
  alias Ixway.Gateway.Routing.{Economic, PlanCache}
  alias Ixway.Operator.{Setting, SettingsCache}
  alias Ixway.Routing.Compiler

  @impl true
  def run(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [regression: :string, dynamic: :boolean, windows: :integer, codex: :boolean]
      )

    windows = Keyword.get(opts, :windows, 1)
    if windows not in 1..600, do: Mix.raise("windows must be in 1..600")
    if opts[:regression] not in [nil, "stall"], do: Mix.raise("unknown regression")
    Mix.Task.run("app.start")
    old = :ets.lookup(SettingsCache.table(), "routing.dispatch")
    target = %{backend: "economic-bench", model: "cheap"}
    other = %{backend: "economic-bench", model: "expensive"}

    intent = %Intent{
      name: "ixway/economic-bench",
      capability: :standard,
      targets: [other, target],
      strategy: {Economic, []}
    }

    facts =
      for {candidate, rate} <- [{other, 10}, {target, 1}] do
        %{
          "target" => %{"backend" => candidate.backend, "model" => candidate.model},
          "ttft_ms" => 100,
          "output_tps" => 100,
          "queue_wait_ms" => 0,
          "input_per_mtok" => rate,
          "output_per_mtok" => rate
        }
      end

    now = System.system_time(:second)

    segments =
      for index <- 0..(windows - 1) do
        left = now + div(index * 600, windows)
        right = now + div((index + 1) * 600, windows)
        {:ok, segment} = Compiler.compile(intent, facts, left, right)
        segment
      end

    plan = %{"segments" => segments, "valid_from" => now, "valid_until" => now + 600}

    config = %{"limit" => 100, "dynamic" => opts[:dynamic] == true}

    SettingsCache.put(%Setting{
      key: "routing.dispatch",
      value: %{"value" => %{"economic-bench" => config}}
    })

    if opts[:dynamic],
      do:
        Dispatch.install_grant(
          target.backend,
          config,
          1,
          100,
          System.monotonic_time(:millisecond) + 10_000
        )

    PlanCache.put(intent.name, plan)
    context = %{intent: intent, request: %{input_tokens: 1_024, max_output_tokens: 256}}
    account_id = prepare_codex(opts[:codex], now)

    call = fn ->
      if opts[:regression] == "stall", do: Process.sleep(2)
      {:ranked, [^target, ^other], _} = Economic.rank(context, intent.targets, [])

      authorize_codex(account_id)

      {:ok, lease, 0} = Dispatch.acquire(target.backend, :interactive, 0)
      Dispatch.release(lease)
    end

    try do
      call.()

      samples =
        1..1_000
        |> Task.async_stream(fn _ -> elem(:timer.tc(call), 0) end, max_concurrency: 20)
        |> Enum.map(fn {:ok, micros} -> micros end)
        |> Enum.sort()

      p95 = Enum.at(samples, 949)

      Mix.shell().info(
        "economic plan + lease: p50=#{Enum.at(samples, 499)}us p95=#{p95}us; limit=500us; selected=cheap; callers=20; dynamic=#{opts[:dynamic] == true}; windows=#{windows}; codex=#{opts[:codex] == true}"
      )

      if p95 > 500, do: Mix.raise("compiled routing component regression: #{p95}us > 500us")
    after
      SettingsCache.delete("routing.dispatch")
      :ets.insert(SettingsCache.table(), old)
      PlanCache.delete(intent.name)
    end
  end

  defp prepare_codex(true, now) do
    id = Ecto.UUID.generate()

    CodexAccounts.put(id, %{
      revision: 1,
      state: "active",
      token_expires_at: now + 3600,
      access_token: "synthetic-not-a-real-token",
      provider_account_id: "bench-account",
      checked_at: now,
      policy: %{
        "key_ids" => Enum.map(1..255, &"other-key-#{&1}") ++ ["bench-key"],
        "models" => Enum.map(1..63, &"other-model-#{&1}") ++ ["cheap"],
        "foreground_reserve_percent" => 20
      },
      quota: %{"allowed" => true, "windows" => [%{"used_percent" => 10, "reset_at" => now + 300}]}
    })

    id
  end

  defp prepare_codex(_, _), do: nil

  defp authorize_codex(nil), do: :ok

  defp authorize_codex(id) do
    {:ok, _, _} = CodexAccounts.authorize(id, "bench-key", "cheap", :interactive)
    :ok
  end
end
