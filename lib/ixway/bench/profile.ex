defmodule Ixway.Bench.Profile do
  @moduledoc """
  A misbehavior profile for `Ixway.Bench.StubProvider`: configurable latency
  distributions, time-varying modulation, and failure injection.

  Modelled on the `mocker` in Bifrost's open-source benchmark harness, which
  injects configurable latency and failures behind a stub provider. One
  build, three consumers:

  1. `mix bench.overhead`'s sustained lane, so the sustained numbers are
     measured against a backend that behaves like a backend rather than one
     that answers instantly and never fails.
  2. `mix ixway.audit` under sustained traffic (ADR-0015) — invariants want
     a provider that can get slow and fail, not a fixture.
  3. Fixtures for diversion hysteresis (ADR-0010) and later adaptive
     behavior, which need a backend that gets slow **on command**.


  ## The distribution is its quantile function

  A latency distribution is declared by the percentiles an operator actually
  reasons about — `%{p50: 20, p90: 120, p99: 900}` — and sampled by
  piecewise-linear interpolation of the **inverse CDF** through those anchor
  points. The consequence worth knowing: the configured percentiles come back
  out *exactly* (the median of the sample is `p50`, its p90 is `p90`), which
  is what makes `ProfileTest` able to assert the distribution rather than
  assert that some numbers came out. Below the median the draw is flat at
  `p50` unless a `:min` is given — a flat `%{p50: 10, p90: 10, p99: 10}` is
  therefore a constant 10ms, not a surprise spread.

  ## Determinism

  Every draw is a pure function of `(seed, request ordinal)`, so a run
  replays: same seed, same sequence of latencies and failures. The ordinal
  comes from an `:atomics` counter, so concurrent requests each get a
  distinct draw and the *multiset* of draws is stable even though which
  request gets which is not.

  ## Time-varying modulation

  `:modulation` multiplies the sampled latency by a factor derived from
  elapsed time since `new/1`, so a run can ramp, step, or spike on a
  schedule — the shapes their mocker built to exercise anomaly detection, and
  the shapes ADR-0010's hysteresis needs to be tested against:

      Profile.new(latency: %{p50: 10, p90: 20, p99: 40},
                  modulation: {:ramp, %{over_ms: 30_000, to: 20.0}})

  The clock is injectable (`:clock`) so modulation is testable without
  sleeping through a ramp.
  """

  @enforce_keys [:counter, :started_ms, :clock]
  defstruct [
    :counter,
    :started_ms,
    :clock,
    :latency,
    :chunk_latency,
    :modulation,
    failure_rate: 0.0,
    failure_scenario: "error-529",
    seed: 0
  ]

  @type quantiles :: %{optional(:min) => number(), p50: number(), p90: number(), p99: number()}

  @type modulation ::
          {:spike, %{every_ms: pos_integer(), for_ms: pos_integer(), to: number()}}
          | {:ramp, %{over_ms: pos_integer(), to: number()}}
          | {:step, %{at_ms: pos_integer(), to: number()}}

  @type t :: %__MODULE__{
          counter: :atomics.atomics_ref(),
          started_ms: integer(),
          clock: (-> integer()),
          latency: quantiles() | nil,
          chunk_latency: quantiles() | nil,
          modulation: modulation() | nil,
          failure_rate: float(),
          failure_scenario: String.t(),
          seed: integer()
        }

  @type plan :: %{
          delay_ms: non_neg_integer(),
          chunk_delay_ms: non_neg_integer(),
          failure: nil | String.t()
        }

  @presets %{
    # Answers immediately and never fails — the original stub's behavior,
    # named so a bench lane can say it chose it.
    instant: [],
    # A healthy cloud provider: fast, with the tail every provider has.
    healthy: [latency: %{p50: 8, p90: 25, p99: 90}, chunk_latency: %{p50: 1, p90: 2, p99: 6}],
    # A local engine under load: slow first token, steady chunks.
    loaded_local: [
      latency: %{p50: 250, p90: 900, p99: 2_500},
      chunk_latency: %{p50: 8, p90: 14, p99: 40}
    ],
    # Intermittent upstream failure, for failover and audit coverage.
    flaky: [latency: %{p50: 15, p90: 60, p99: 200}, failure_rate: 0.05],
    # Periodic latency spikes — the shape a diversion latch has to survive
    # without flapping (ADR-0010).
    spiky: [
      latency: %{p50: 20, p90: 60, p99: 150},
      modulation: {:spike, %{every_ms: 10_000, for_ms: 2_000, to: 15.0}}
    ],
    # Monotonic degradation — the shape that should latch a diversion and
    # keep it latched.
    degrading: [
      latency: %{p50: 20, p90: 60, p99: 150},
      modulation: {:ramp, %{over_ms: 60_000, to: 25.0}}
    ]
  }

  @doc """
  Builds a profile. Options mirror the struct fields; `:clock` defaults to a
  monotonic millisecond reader and exists so modulation can be tested without
  waiting out a ramp.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    clock = Keyword.get(opts, :clock, &default_clock/0)

    struct!(
      __MODULE__,
      Keyword.merge(opts,
        counter: :atomics.new(1, signed: false),
        started_ms: clock.(),
        clock: clock
      )
    )
  end

  @doc """
  Builds one of the named presets, with `opts` overriding its settings.

  Names: #{@presets |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &"`#{&1}`")}.
  """
  @spec preset(atom(), keyword()) :: t()
  def preset(name, opts \\ []) do
    case Map.fetch(@presets, name) do
      {:ok, settings} -> new(Keyword.merge(settings, opts))
      :error -> raise ArgumentError, "unknown bench profile #{inspect(name)}"
    end
  end

  @doc "The preset names, for CLI validation and error messages."
  @spec preset_names() :: [atom()]
  def preset_names, do: @presets |> Map.keys() |> Enum.sort()

  @doc """
  Draws the next request's plan: how long to wait before answering, how long
  between streamed chunks, and whether this request fails.

  Advances the profile's request ordinal, so two calls never return the same
  draw. `nil` yields the do-nothing plan, which is what lets every call site
  treat "no profile configured" as "a profile that behaves perfectly".
  """
  @spec plan(t() | nil) :: plan()
  def plan(nil), do: %{delay_ms: 0, chunk_delay_ms: 0, failure: nil}

  def plan(%__MODULE__{} = profile) do
    ordinal = :atomics.add_get(profile.counter, 1, 1)
    base = profile.seed * 0x2545F4914F6CDD1D + ordinal

    u_failure = uniform(base, 1)
    u_latency = uniform(base, 2)
    u_chunk = uniform(base, 3)

    factor = modulation_factor(profile)

    %{
      delay_ms: sample(profile.latency, u_latency, factor),
      chunk_delay_ms: sample(profile.chunk_latency, u_chunk, factor),
      failure: if(u_failure < profile.failure_rate, do: profile.failure_scenario)
    }
  end

  @doc """
  The value of the profile's quantile function at `u`, unmodulated.

  Public because it is the definition the distribution test asserts against:
  `quantile(q, 0.9)` must be the configured `p90`, and no sampler that
  disagrees with its own quantile function can be trusted to produce the
  distribution it advertises.
  """
  @spec quantile(quantiles() | nil, float()) :: float()
  def quantile(nil, _u), do: 0.0

  def quantile(%{} = q, u) do
    min = Map.get(q, :min, q.p50)

    cond do
      u <= 0.0 -> min * 1.0
      u < 0.5 -> interpolate(u, 0.0, min, 0.5, q.p50)
      u < 0.9 -> interpolate(u, 0.5, q.p50, 0.9, q.p90)
      u < 0.99 -> interpolate(u, 0.9, q.p90, 0.99, q.p99)
      true -> q.p99 * 1.0
    end
  end

  @doc """
  The current modulation multiplier — 1.0 when no modulation is configured.

  Exposed so a bench report can state what the backend was doing rather than
  only what it configured.
  """
  @spec modulation_factor(t()) :: float()
  def modulation_factor(%__MODULE__{modulation: nil}), do: 1.0

  def modulation_factor(%__MODULE__{modulation: modulation} = profile) do
    elapsed = profile.clock.() - profile.started_ms
    factor(modulation, max(elapsed, 0))
  end

  @doc "How many draws this profile has served — the stub's request count."
  @spec draws(t()) :: non_neg_integer()
  def draws(%__MODULE__{counter: counter}), do: :atomics.get(counter, 1)

  @doc "A description of the profile, for bench report manifests."
  @spec describe(t() | nil) :: map()
  def describe(nil), do: %{"kind" => "none"}

  def describe(%__MODULE__{} = profile) do
    %{
      "kind" => "profile",
      "latency_ms" => stringify(profile.latency),
      "chunk_latency_ms" => stringify(profile.chunk_latency),
      "failure_rate" => profile.failure_rate,
      "failure_scenario" => profile.failure_scenario,
      "modulation" => describe_modulation(profile.modulation),
      "seed" => profile.seed
    }
  end

  defp describe_modulation(nil), do: nil

  defp describe_modulation({kind, opts}),
    do: Map.new(opts, fn {k, v} -> {to_string(k), v} end) |> Map.put("kind", to_string(kind))

  defp stringify(nil), do: nil
  defp stringify(%{} = q), do: Map.new(q, fn {k, v} -> {to_string(k), v} end)

  # A spike is on for `for_ms` out of every `every_ms`, measured from the
  # profile's start — so two stubs built in the same run spike together,
  # which is what makes a fleet-wide spike expressible.
  defp factor({:spike, %{every_ms: every, for_ms: for_ms, to: to}}, elapsed) do
    if rem(elapsed, every) < for_ms, do: to * 1.0, else: 1.0
  end

  defp factor({:ramp, %{over_ms: over, to: to}}, elapsed) do
    progress = min(elapsed / over, 1.0)
    1.0 + (to - 1.0) * progress
  end

  defp factor({:step, %{at_ms: at, to: to}}, elapsed) do
    if elapsed >= at, do: to * 1.0, else: 1.0
  end

  defp sample(nil, _u, _factor), do: 0
  defp sample(q, u, factor), do: q |> quantile(u) |> Kernel.*(factor) |> round() |> max(0)

  defp interpolate(u, u0, v0, u1, v1), do: v0 + (v1 - v0) * (u - u0) / (u1 - u0)

  # SplitMix64's finalizer, not a re-seeded `:rand` generator. Re-seeding
  # `:rand` per request is the obvious way to make a draw a pure function of
  # (seed, ordinal), and it is measurably wrong: seeds here are consecutive
  # integers, and the first outputs of consecutively-seeded streams stay
  # correlated. A 5% failure rate came out at 1.3% and the p90 of a sampled
  # distribution landed 15% low — the distribution test caught both. This
  # finalizer is a bijection with full avalanche, so consecutive inputs give
  # decorrelated outputs, which is exactly the property a counter-driven
  # sampler needs. `stream` separates the three draws one request makes.
  @u64 0xFFFFFFFFFFFFFFFF
  @two_pow_64 18_446_744_073_709_551_616

  defp uniform(base, stream) do
    import Bitwise

    z = base * 0x9E3779B97F4A7C15 + stream &&& @u64
    z = bxor(z, z >>> 30) * 0xBF58476D1CE4E5B9 &&& @u64
    z = bxor(z, z >>> 27) * 0x94D049BB133111EB &&& @u64

    bxor(z, z >>> 31) / @two_pow_64
  end

  defp default_clock, do: System.monotonic_time(:millisecond)
end
