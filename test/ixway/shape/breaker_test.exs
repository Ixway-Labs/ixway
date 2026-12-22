defmodule Ixway.Shape.BreakerTest do
  @moduledoc """
  The per-node circuit breaker under shaping.

  The breaker state is shared by every process on
  the node, so this module is `async: false`, resets them on entry and exit,
  and restores the `Ixway.Shape` env it overrides.
  """

  use ExUnit.Case, async: false

  alias Ixway.Shape.Breaker

  @threshold 3

  setup do
    original = Application.fetch_env(:ixway, Ixway.Shape)
    Breaker.reset()

    on_exit(fn ->
      Breaker.reset()
      :telemetry.detach({__MODULE__, :opened})

      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Shape, value)
        :error -> Application.delete_env(:ixway, Ixway.Shape)
      end
    end)

    :ok
  end

  defp configure(extra) do
    Application.put_env(
      :ixway,
      Ixway.Shape,
      Keyword.merge([breaker_threshold: @threshold], extra)
    )
  end

  defp watch_opened do
    :telemetry.attach(
      {__MODULE__, :opened},
      [:ixway, :shape, :breaker_opened],
      &__MODULE__.forward/4,
      self()
    )
  end

  @doc false
  def forward(event, measurements, metadata, pid), do: send(pid, {event, measurements, metadata})

  test "a reset breaker is closed with no failures on record" do
    configure([])
    Breaker.reset()

    assert Breaker.failures() == 0
    refute Breaker.open?()
  end

  test "failures short of the threshold count up but leave the breaker closed" do
    configure([])
    watch_opened()

    for n <- 1..(@threshold - 1) do
      Breaker.record_failure()
      assert Breaker.failures() == n
      refute Breaker.open?(), "opened after #{n} of #{@threshold} failures"
    end

    refute_received {[:ixway, :shape, :breaker_opened], _measurements, _metadata}
  end

  test "the threshold-th consecutive failure opens the breaker and announces it once" do
    configure([])
    watch_opened()

    for _n <- 1..@threshold, do: Breaker.record_failure()

    assert Breaker.open?()
    assert_received {[:ixway, :shape, :breaker_opened], %{count: 1}, %{}}
    refute_received {[:ixway, :shape, :breaker_opened], _measurements, _metadata}
  end

  test "a success resets the consecutive count, so failures have to be consecutive to latch" do
    configure([])

    for _n <- 1..(@threshold - 1), do: Breaker.record_failure()
    Breaker.record_success()
    assert Breaker.failures() == 0

    for _n <- 1..(@threshold - 1), do: Breaker.record_failure()
    refute Breaker.open?()
  end

  test "an open breaker stays open for the cooldown" do
    configure(breaker_cooldown_ms: :timer.minutes(5))

    for _n <- 1..@threshold, do: Breaker.record_failure()

    assert Breaker.open?()
    assert Breaker.open?()
    assert Breaker.failures() == @threshold
  end

  test "past the cooldown the breaker goes half-open: one request through, and one more failure re-latches" do
    configure(breaker_cooldown_ms: 0)
    watch_opened()

    for _n <- 1..@threshold, do: Breaker.record_failure()
    assert_received {[:ixway, :shape, :breaker_opened], _measurements, _metadata}

    # The cooldown has already elapsed, so the next look lets a request
    # through and leaves the count one short of the threshold.
    refute Breaker.open?()
    assert Breaker.failures() == @threshold - 1

    Breaker.record_failure()
    assert Breaker.failures() == @threshold
    assert_received {[:ixway, :shape, :breaker_opened], _measurements, _metadata}

    # With a zero cooldown the re-latched breaker is half-open again at once;
    # a success from the request it lets through closes it for good.
    refute Breaker.open?()
    Breaker.record_success()
    assert Breaker.failures() == 0
    refute Breaker.open?()
  end

  test "one live probe owns recovery, stale turns cannot close it, and a dead probe can be replaced" do
    configure(breaker_cooldown_ms: 0)
    {:ok, old} = Breaker.checkout()
    for _ <- 1..@threshold, do: Breaker.record_failure(old)

    owner = self()

    task =
      Task.async(fn ->
        send(owner, {:probe, Breaker.checkout()})

        receive do
          :exit -> :ok
        after
          5000 -> flunk("probe owner never released")
        end
      end)

    assert_receive {:probe, {:ok, generation}}
    assert generation != old
    assert :ok = Breaker.record_success(old)
    assert :open = Breaker.checkout()
    send(task.pid, :exit)
    assert :ok = Task.await(task)
    assert {:ok, replacement} = Breaker.checkout()
    assert :open = Breaker.checkout()
    assert :ok = Breaker.record_failure(generation)
    assert :ok = Breaker.record_success(replacement)
    assert {:ok, _} = Breaker.checkout()
    assert Breaker.failures() == 0
  end

  test "reset clears the count and the opened-at mark" do
    configure(breaker_cooldown_ms: :timer.minutes(5))

    for _n <- 1..@threshold, do: Breaker.record_failure()
    assert Breaker.open?()

    assert Breaker.reset() == :ok

    assert Breaker.failures() == 0
    refute Breaker.open?()
  end
end
