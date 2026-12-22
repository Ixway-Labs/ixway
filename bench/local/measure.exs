Code.prepend_paths(
  System.fetch_env!("LOCAL_BENCH_PATHS")
  |> File.read!()
  |> String.split("\n", trim: true)
)

{:ok, _} = Application.ensure_all_started(:benchee)
Code.require_file("cases.exs", __DIR__)

defmodule Ixway.LocalBench.Measure do
  alias Ixway.LocalBench.Cases

  def run(plan) do
    unless Mix.env() == :test and Process.whereis(Ixway.Supervisor) == nil,
      do: raise("native scenarios require an isolated no-start test VM")

    if Enum.any?(plan["cases"], fn {id, _} ->
         String.starts_with?(id, ["observe.settlement/", "gateway.auth/"])
       end) do
      {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
      Application.put_env(:ixway, :warm_caches, false)

      {:ok, _} =
        Supervisor.start_link(
          [
            {Phoenix.PubSub, name: Ixway.PubSub},
            {Ixway.Pricing.Table, sweep: false},
            {Ixway.Gateway.KeyCache, sweep: false}
          ],
          strategy: :one_for_one
        )
    end

    vm = %{
      otp: to_string(:erlang.system_info(:system_version)),
      elixir: System.version(),
      architecture: to_string(:erlang.system_info(:system_architecture)),
      schedulers: System.schedulers_online(),
      word_size: :erlang.system_info(:wordsize),
      benchee: to_string(Application.spec(:benchee, :vsn))
    }

    Enum.reduce(plan["cases"], %{}, fn {id, batch}, rows ->
      [family, shape] = String.split(id, "/", parts: 2)
      {input, operation, valid?} = Cases.build(family, shape)

      digest =
        input
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      metadata = %{fixture: digest, batch: batch}

      row =
        if valid?.(operation.(input)) do
          fun = fn -> Enum.each(1..batch, fn _ -> operation.(input) end) end
          data = if plan["mode"] == "smoke", do: %{}, else: measure(fun, plan)
          Map.merge(metadata, %{valid: valid?.(operation.(input)), phases: data})
        else
          Map.put(metadata, :valid, false)
        end

      next = Map.put(rows, id, row)
      output = System.fetch_env!("LOCAL_BENCH_OUTPUT")
      File.write!(output <> ".partial", Jason.encode!(%{cases: next, vm: vm}))
      File.rename!(output <> ".partial", output)
      next
    end)
  end

  defp measure(fun, plan) do
    deadline = System.monotonic_time(:millisecond) + plan["warmup_ms"]
    warm(fun, deadline)

    for {name, option, field} <- [
          {"ns", :time, :run_time_data},
          {"bytes", :memory_time, :memory_usage_data},
          {"reductions", :reduction_time, :reductions_data}
        ],
        into: %{} do
      options = [
        parallel: 1,
        time: 0,
        warmup: 0,
        formatters: [],
        max_sample_size: plan["cap"],
        exclude_outliers: false,
        print: [benchmarking: false, configuration: false, fast_warning: false]
      ]

      start = System.monotonic_time(:microsecond)

      suite =
        Benchee.run(%{"operation" => fun}, Keyword.put(options, option, plan["window_ms"] / 1000))

      elapsed = System.monotonic_time(:microsecond) - start
      [scenario] = suite.scenarios
      samples = Map.fetch!(scenario, field).samples
      {name, %{samples: samples, elapsed_us: elapsed, capped: length(samples) >= plan["cap"]}}
    end
  end

  defp warm(fun, deadline) do
    fun.()
    if System.monotonic_time(:millisecond) < deadline, do: warm(fun, deadline)
  end
end

System.fetch_env!("LOCAL_BENCH_PLAN")
|> File.read!()
|> Jason.decode!()
|> Ixway.LocalBench.Measure.run()
