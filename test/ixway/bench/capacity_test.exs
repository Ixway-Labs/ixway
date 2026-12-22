defmodule Ixway.Bench.CapacityTest do
  # Runs real HTTP against a local stub, like SustainedTest — same reason.
  use ExUnit.Case, async: false

  alias Ixway.Bench.{Capacity, Profile, StubProvider}

  @body Jason.encode!(%{
          "model" => "claude-bench",
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "bench"}]
        })

  describe "halt?/2 — the pure stop decision" do
    test "never halts with fewer than two reports" do
      refute Capacity.halt?([], 0.5)
      refute Capacity.halt?([%{"success_rate" => 0.0}], 0.5)
    end

    test "halts once the two most recent steps both fall below the floor" do
      reports = [%{"success_rate" => 0.1}, %{"success_rate" => 0.2}, %{"success_rate" => 1.0}]
      assert Capacity.halt?(reports, 0.5)
    end

    test "keeps going when only the most recent step is bad" do
      reports = [%{"success_rate" => 0.1}, %{"success_rate" => 1.0}, %{"success_rate" => 1.0}]
      refute Capacity.halt?(reports, 0.5)
    end

    test "keeps going when both recent steps are healthy" do
      reports = [%{"success_rate" => 1.0}, %{"success_rate" => 0.99}]
      refute Capacity.halt?(reports, 0.5)
    end
  end

  describe "default_steps/0" do
    test "is a non-empty ascending ramp" do
      steps = Capacity.default_steps()

      refute Enum.empty?(steps)
      assert steps == Enum.sort(steps)
      assert Enum.all?(steps, &(&1 > 0))
    end
  end

  describe "a clean ramp" do
    setup do
      {:ok, url: StubProvider.start(always: "bench-stream")}
    end

    test "runs every configured step, in order, and reports each rate", %{url: url} do
      reports =
        Capacity.run(
          url: url <> "/v1/messages",
          headers: [{"content-type", "application/json"}],
          body: @body,
          steps: [20, 40],
          duration_ms: 300,
          cooldown_ms: 0
        )

      assert Enum.map(reports, & &1["offered_rps"]) == [20, 40]
      assert Enum.all?(reports, &(&1["success_rate"] == 1.0))
    end
  end

  describe "a ramp against a backend that never succeeds" do
    test "halts before exhausting the configured steps" do
      profile = Profile.new(failure_rate: 1.0, failure_scenario: "error-529")
      url = StubProvider.start(always: "bench-stream", profile: profile)

      reports =
        Capacity.run(
          url: url <> "/v1/messages",
          headers: [{"content-type", "application/json"}],
          body: @body,
          profile: profile,
          steps: [20, 20, 20, 20, 20],
          duration_ms: 200,
          cooldown_ms: 0,
          failure_floor: 0.5
        )

      # Every step fails, so the halt fires as soon as two reports exist —
      # the sweep must not run all five configured steps against a backend
      # that already proved it cannot serve two in a row.
      assert length(reports) == 2
      assert Enum.all?(reports, &(&1["success_rate"] == 0.0))
    end
  end
end
