defmodule Ixway.Gateway.SaturationTest do
  @moduledoc """
  The diversion control loop for serialized backends.

  The interesting behaviour is not the threshold, it is the latch. A bare
  `depth >= limit` test oscillates: on a serialized backend the moment one
  request finishes the depth drops below the line, the next request goes
  local, and it is instantly saturated again — so traffic alternates on every
  completion, paying cloud prices while keeping the local queue full. These
  tests pin the latch, the low-water release, and the damping window.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Backend, InFlight, LatencyPredictor, Saturation}
  alias Ixway.Latency.GradientBoostedStumps

  setup do
    Ixway.GlobalState.isolate()
    :ok
  end

  defp backend(id, max_parallel) do
    %Backend{
      id: id,
      dialect: :anthropic,
      base_url: "http://localhost:1",
      max_parallel: max_parallel
    }
  end

  test "a backend with no declared capacity is never saturated" do
    # Inventing a limit would divert traffic off a backend that was coping.
    b = backend("unknown", nil)
    for _ <- 1..50, do: InFlight.checkout("unknown")

    assert Saturation.check(b) == :available
  end

  test "a serialized backend saturates at its first concurrent request" do
    b = backend("ollama", 1)

    assert Saturation.check(b) == :available

    InFlight.checkout("ollama")
    assert {:saturated, 1, 1} = Saturation.check(b)
  end

  test "the latch holds until the queue drains, not merely until it dips" do
    b = backend("ollama", 2)

    a = InFlight.checkout("ollama")
    InFlight.checkout("ollama")
    assert {:saturated, 2, 2} = Saturation.check(b)

    # One completes. Depth is now 1 — below the limit, but above low water.
    # A bare threshold would send the next request straight back at a backend
    # that is still busy; the latch must not.
    InFlight.checkin(a)
    assert {:saturated, 1, 2} = Saturation.check(b)
  end

  test "release needs both a drained queue and an elapsed dwell" do
    b = backend("ollama", 1)

    lease = InFlight.checkout("ollama")
    assert {:saturated, 1, 1} = Saturation.check(b)

    # Fully drained, but the damping window has not elapsed: still diverted.
    InFlight.checkin(lease)
    assert {:saturated, 0, 1} = Saturation.check(b)
    assert Saturation.diverting?("ollama")

    # Damping is what stops a single fast completion mid-burst from flipping
    # the decision back before the queue has actually recovered. Expire the
    # latch by rewinding its deadline rather than sleeping through the real
    # dwell — the release path below still has to read it and drop the latch.
    :ets.insert(
      InFlight.diverting_table(),
      {"ollama", System.monotonic_time(:millisecond) - 1}
    )

    assert Saturation.check(b) == :available
    refute Saturation.diverting?("ollama")
  end

  test "a dead counter reports available rather than saturated" do
    # depth/1 returns 0 both for an idle backend and for missing accounting.
    # Treating "no signal" as saturation would divert everything to the cloud
    # on the strength of a counter that does not exist.
    b = backend("ollama", 1)
    :ok = Supervisor.terminate_child(Ixway.Supervisor, InFlight)

    assert InFlight.unavailable?()
    assert Saturation.check(b) == :available

    {:ok, _pid} = Supervisor.restart_child(Ixway.Supervisor, InFlight)
  end

  test "an accepted learned estimate feeds the SLO arm and a broken model falls back" do
    b = backend("learned", nil)
    features = %{"input_tokens" => 2_000, "queue_depth" => 0}

    LatencyPredictor.put(
      "learned",
      %{
        "algorithm" => "ixway.gbdt-stumps.v1",
        "base_ms" => 5_000.0,
        "features" => GradientBoostedStumps.features(),
        "stumps" => []
      },
      %{learned_mape: 0.1, analytic_mape: 0.4}
    )

    assert Saturation.check(b, 1_000, features) == {:slo_breach, 5_000, 1_000}

    LatencyPredictor.put("learned", %{"algorithm" => "broken"}, %{})
    assert Saturation.check(b, 1_000, features) == :available
  end
end
