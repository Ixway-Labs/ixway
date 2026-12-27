defmodule Ixway.Bench.RegressionTest do
  use ExUnit.Case, async: true

  alias Ixway.Bench.{Regression, Rig}

  describe "every seed" do
    test "can be armed and disarmed — a seed that parses but cannot arm dies at Rig.start!" do
      # The shape_stall seed shipped with a parse clause and no arm clause,
      # and the first red run died in `Server.start/1` with a
      # FunctionClauseError. Parsing is not the whole lifecycle.
      for seed <- Regression.seeds() do
        assert :ok = Regression.arm(seed), "#{seed} does not arm"
        assert :ok = Regression.disarm(seed), "#{seed} does not disarm"
      end
    end
  end

  describe ":shape_stall" do
    test "is a seed --regression accepts" do
      assert :shape_stall in Regression.seeds()
      assert {:ok, :shape_stall} = Regression.parse("shape_stall")
    end

    test "stalls a request that asks for shaping by the bench policy" do
      conn =
        Plug.Test.conn(:post, "/v1/messages")
        |> Plug.Conn.put_req_header("x-ixway-policy", Rig.shaped_policy())

      started = System.monotonic_time(:millisecond)
      assert :ok = Regression.apply_to_request(:shape_stall, conn)

      # A lower bound only — `Process.sleep/1` guarantees at least the stall
      # and the test has no business asserting how much longer the scheduler
      # took.
      assert System.monotonic_time(:millisecond) - started >= Regression.shape_stall_ms()
    end

    test "leaves a passthrough request alone, so only the shaped_* gates can catch it" do
      # The whole point of the seed: a stall that hit every request would
      # fail the passthrough ceilings too and prove nothing about the new
      # gates. An unshaped request returns without sleeping.
      #
      # The *minimum* over several calls, not one call: a single wall-clock
      # reading says nothing on a loaded box, where the scheduler can pause a
      # process that is doing nothing for longer than the stall itself — which
      # is how this assertion flaked. A real stall makes every reading at
      # least `shape_stall_ms`; a header check makes the smallest of them
      # negligible however busy the machine is.
      conn = Plug.Test.conn(:post, "/v1/messages")

      fastest =
        Enum.min(
          for _attempt <- 1..5 do
            started = System.monotonic_time(:microsecond)
            assert :ok = Regression.apply_to_request(:shape_stall, conn)
            System.monotonic_time(:microsecond) - started
          end
        )

      assert fastest < Regression.shape_stall_ms() * 1000
    end
  end

  test ":stored_stall holds Responses requests and no others" do
    held = fn path ->
      {elapsed_us, :ok} =
        :timer.tc(fn ->
          Regression.apply_to_request(:stored_stall, Plug.Test.conn(:post, path))
        end)

      elapsed_us
    end

    assert held.("/v1/responses") >= 50_000
    assert Enum.min(for _attempt <- 1..5, do: held.("/v1/messages")) < 50_000
  end

  describe ":trace_stall" do
    test "targets only the traced gateway arm" do
      traced =
        Plug.Test.conn(:post, "/v1/messages")
        |> Plug.Conn.put_req_header(
          "traceparent",
          "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
        )

      started = System.monotonic_time(:millisecond)
      assert :ok = Regression.apply_to_request(:trace_stall, traced)
      assert System.monotonic_time(:millisecond) - started >= Regression.trace_stall_ms()

      fastest =
        Enum.min(
          for _attempt <- 1..5 do
            started = System.monotonic_time(:microsecond)

            assert :ok =
                     Regression.apply_to_request(
                       :trace_stall,
                       Plug.Test.conn(:post, "/v1/messages")
                     )

            System.monotonic_time(:microsecond) - started
          end
        )

      assert fastest < Regression.trace_stall_ms() * 1_000
    end
  end
end
