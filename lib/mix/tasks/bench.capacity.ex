defmodule Mix.Tasks.Bench.Capacity do
  @shortdoc "Ramps the sustained lane's offered rate to find where ixway buckles"

  @moduledoc """
  `mix bench.overhead`'s sustained lane is calibrated at a single rate known
  to be safe (100rps, ADR-0020) — it's a regression gate, not a capacity
  search. This task runs the same open-loop lane
  (`Ixway.Bench.Sustained`, via `Ixway.Bench.Capacity`) at a **ramp** of
  offered rates against the same running gateway, one step after another,
  so a single invocation shows where things start to buckle instead of
  asserting one point.

  Exploratory, not a gate: nothing here is wired into `bench/budget.json`
  or CI. Results print as a table and are written to `bench/capacity.json`
  (gitignored, like `bench/overhead.json`).

      mix bench.capacity
      mix bench.capacity --stub-profile healthy
      mix bench.capacity --stub-profile loaded_local
      mix bench.capacity --steps 500,1000,2000,4000,8000 --duration 20
      mix bench.capacity --failure-floor 0.9

  ## Reading the output

  Watch `failures` for `http_529` as the rate climbs — that's
  `Ixway.Gateway.Admission`'s shed valve doing its job (refusing new work
  before the node runs out of headroom), not a defect. Timeouts, connection
  resets, or `peak_rss_mb` that keeps climbing step over step instead of
  plateauing are the things worth a closer look.

  The ramp stops early once two consecutive steps both fall below
  `--failure-floor` (default 0.5) — see `Ixway.Bench.Capacity.halt?/2`. A
  run that stops before its last configured step found its ceiling; a run
  that reaches the end without stopping did not — try a higher `--steps`
  list.

  Same setup as `mix bench.overhead` (`Ixway.Bench.Rig`): the observe
  pipeline is detached and verified for the duration of the run, so this
  measures the relay hot path, not Postgres writes made on its behalf.
  """

  use Mix.Task

  alias Ixway.Bench.{Capacity, Profile, Rig}

  @requirements ["app.start"]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [
          steps: :string,
          duration: :integer,
          cooldown: :integer,
          failure_floor: :float,
          stub_profile: :string,
          regression: :string
        ]
      )

    steps = parse_steps(opts[:steps])
    regression = Rig.parse_regression!(opts[:regression])
    stub_profile = Rig.parse_stub_profile!(opts[:stub_profile])

    rig = Rig.start!(regression, stub_profile)

    body =
      Jason.encode!(%{
        "model" => Rig.model(),
        "max_tokens" => 256,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "bench"}]
      })

    planned = steps || Capacity.default_steps()

    Mix.shell().info(
      "capacity ramp: #{Enum.join(planned, ", ")} rps, " <>
        "#{opts[:duration] || 15}s/step, #{opts[:cooldown] || 2}s cooldown" <>
        profile_note(stub_profile)
    )

    try do
      run_opts =
        [
          url: rig.gateway_url <> "/v1/messages",
          headers: Rig.gateway_headers(rig.token),
          body: body,
          profile: stub_profile,
          steps: steps,
          duration_ms: opt_ms(opts[:duration]),
          cooldown_ms: opt_ms(opts[:cooldown]),
          failure_floor: opts[:failure_floor]
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      reports = Capacity.run(run_opts)

      print(reports, planned)

      File.mkdir_p!("bench")
      File.write!("bench/capacity.json", Jason.encode!(reports, pretty: true))
      Mix.shell().info("\nwritten to bench/capacity.json")
    after
      Rig.stop!(regression, rig.keepalive)
    end
  end

  defp opt_ms(nil), do: nil
  defp opt_ms(seconds), do: seconds * 1000

  defp profile_note(nil), do: " (backend: instant)"
  defp profile_note(profile), do: " (backend: #{Profile.describe(profile)["kind"]})"

  defp parse_steps(nil), do: nil

  defp parse_steps(value) do
    value
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.to_integer()))
  rescue
    ArgumentError -> Mix.raise("--steps must be a comma-separated list of integers, got #{value}")
  end

  defp print(reports, planned) do
    Mix.shell().info("\n#{header()}")
    Enum.each(reports, &Mix.shell().info(row(&1)))

    if length(reports) < length(planned) do
      next = Enum.at(planned, length(reports))

      Mix.shell().info(
        "\nhalted after #{length(reports)}/#{length(planned)} steps — two steps in a row " <>
          "fell below the failure floor, so #{next} rps and beyond were not offered."
      )
    else
      Mix.shell().info(
        "\nran all #{length(planned)} planned steps without hitting the failure floor — " <>
          "the ceiling (if any) is at or above #{List.last(planned)} rps."
      )
    end
  end

  defp header do
    pad("rps", 6) <>
      pad("achieved", 9) <>
      pad("success", 8) <>
      pad("ttft p50/p99", 17) <>
      pad("rss peak/growth", 18) <>
      pad("slip p50/max", 14) <>
      "failures"
  end

  defp row(report) do
    pad(to_string(report["offered_rps"]), 6) <>
      pad(to_string(report["achieved_rps"]), 9) <>
      pad(pct(report["success_rate"]), 8) <>
      pad("#{report["ttft_ms"]["p50"]}/#{report["ttft_ms"]["p99"]}ms", 17) <>
      pad("#{report["peak_rss_mb"]}/#{report["rss_growth_mb"]}MB", 18) <>
      pad("#{report["schedule_slip_ms"]["p50"]}/#{report["schedule_slip_ms"]["max"]}ms", 14) <>
      failures(report["failures"])
  end

  defp pct(nil), do: "-"
  defp pct(rate), do: "#{Float.round(rate * 100, 1)}%"

  defp failures(failures) when map_size(failures) == 0, do: "-"

  defp failures(failures),
    do: Enum.map_join(failures, ", ", fn {reason, count} -> "#{reason} x#{count}" end)

  defp pad(str, width), do: String.pad_trailing(str, width)
end
