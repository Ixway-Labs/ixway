defmodule Ixway.Bench.Capacity do
  @moduledoc """
  A fixed-RPS ramp: runs `Ixway.Bench.Sustained` at successively higher
  offered rates against the same running gateway, so one invocation can show
  *where* the system starts to buckle instead of asserting a single point.

  ## Why a ramp, not one big number

  `mix bench.overhead`'s sustained lane exists to catch a regression against
  a rate already known to be safe (ADR-0020) — it was calibrated at 100rps
  and stays there on purpose, so a green run means "still fine", never "this
  is the ceiling". Finding the ceiling needs the offered rate to climb until
  something gives, which is what this module does: the same open-loop
  `Sustained.run/1` lane, run once per step in `:steps`, each for
  `:duration_ms`, with a `:cooldown_ms` pause between steps.

  ## Stopping early

  Every step runs unless the two most recent both fall below
  `:failure_floor` (default 0.5). One bad step can be noise — a GC pause, a
  scheduler blip, `Ixway.Gateway.Admission` shedding a handful of requests
  right at its threshold; two in a row means the system did not recover
  between offered rates, and burning wall-clock on the remaining, higher
  steps would not teach anything new. `halt?/2` is the pure decision, kept
  separate from the HTTP loop so it's testable without a stub server.

  ## What "buckling" should look like here

  `Ixway.Gateway.Admission` is a real shed valve: at capacity it should
  answer `529` with `Retry-After` *before* reading the body, not queue
  requests until the node OOMs. A clean rise in the `"failures"` histogram
  under `"http_529"` as the ramp climbs is the valve doing its job. Timeouts,
  connection resets, or RSS that keeps climbing step over step rather than
  plateauing are not — that is the class of thing this ramp exists to
  surface (the ADR-0015 lesson, that some defects only show up under
  *sustained* load, turned into a search across rates rather than a single
  gate at one).

  This is an exploratory tool, not a CI gate — nothing here is wired into
  `bench/budget.json`. `mix bench.capacity` is the CLI entry point.
  """

  alias Ixway.Bench.Sustained

  @default_steps [250, 500, 1_000, 1_500, 2_000, 3_000, 4_000, 5_000, 6_000, 8_000, 10_000]
  @default_duration_ms 15_000
  @default_cooldown_ms 2_000
  @default_failure_floor 0.5

  @type opts :: [
          steps: [pos_integer()],
          duration_ms: pos_integer(),
          cooldown_ms: non_neg_integer(),
          failure_floor: float(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary(),
          profile: Ixway.Bench.Profile.t() | nil
        ]

  @doc "The default rate ramp, ascending."
  @spec default_steps() :: [pos_integer()]
  def default_steps, do: @default_steps

  @doc """
  Runs the ramp, returning one `Ixway.Bench.Sustained` report per step
  actually run, in the order `:steps` gave them — shorter than `:steps`
  itself when `halt?/2` calls it early.
  """
  @spec run(opts()) :: [map()]
  def run(opts) do
    steps = Keyword.get(opts, :steps, @default_steps)
    duration_ms = Keyword.get(opts, :duration_ms, @default_duration_ms)
    cooldown_ms = Keyword.get(opts, :cooldown_ms, @default_cooldown_ms)
    floor = Keyword.get(opts, :failure_floor, @default_failure_floor)
    common = Keyword.take(opts, [:url, :headers, :body, :profile])

    run_steps(steps, common, duration_ms, cooldown_ms, floor, [])
  end

  @doc """
  Whether the ramp should stop after `reports` (most recent report first):
  true once the two most recent steps both fell below `floor`'s success
  rate. A single bad step is not enough — see the moduledoc.
  """
  @spec halt?([map()], float()) :: boolean()
  def halt?([recent, previous | _rest], floor),
    do: recent["success_rate"] < floor and previous["success_rate"] < floor

  def halt?(_reports, _floor), do: false

  defp run_steps([], _common, _duration_ms, _cooldown_ms, _floor, acc), do: Enum.reverse(acc)

  defp run_steps([rps | rest], common, duration_ms, cooldown_ms, floor, acc) do
    report = Sustained.run(Keyword.merge(common, rps: rps, duration_ms: duration_ms))
    acc = [report | acc]

    if halt?(acc, floor) do
      Enum.reverse(acc)
    else
      # Skip the pause after the last step — nothing left to settle for.
      if cooldown_ms > 0 and rest != [], do: Process.sleep(cooldown_ms)
      run_steps(rest, common, duration_ms, cooldown_ms, floor, acc)
    end
  end
end
