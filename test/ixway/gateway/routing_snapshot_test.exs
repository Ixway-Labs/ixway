defmodule Ixway.Gateway.RoutingSnapshotTest do
  @moduledoc """
  Replay fidelity: enough recorded state to evaluate a policy that was never
  run.

  There is a distinction here that is easy to lose. Recording *what
  happened* — which backend was chosen, what was tried — is table stakes.
  The claim is stronger: enough state to answer **"would a different policy
  have chosen differently?"** retroactively, without a holdout.

  That requires two things this file defends.

  **State for candidates that were never reached.** The backend a latency-first
  policy would have picked is precisely the one the priority-first policy never
  tried, so a record covering only attempts cannot answer the question. And the
  values are ephemeral ETS state — gone within seconds, unrecoverable at any
  price if not captured at the decision point.

  **Structured outcomes.** `"{:diverted, 1, 1}"` is a sentence about a
  decision, not data about one. Answering "was it at its limit, and by how
  much" from that needs a parser for our own `inspect` output, which is not a
  wire format.
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{
    Capability,
    InFlight,
    Registry,
    RoutingDecision,
    RoutingSnapshot,
    Saturation
  }

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway)

    Application.put_env(:ixway, Ixway.Gateway,
      backends: [
        %{
          id: "snap-local",
          dialect: :anthropic,
          engine: :ollama,
          base_url: "http://localhost:1",
          auth: :none,
          models: ["m"],
          max_parallel: 1,
          priority: 10
        },
        %{
          id: "snap-cloud",
          dialect: :anthropic,
          engine: :cloud,
          base_url: "http://localhost:2",
          auth: :none,
          models: ["m"],
          priority: 20
        }
      ],
      aliases: [],
      baseline: nil
    )

    Registry.reload()
    Capability.reset()

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
      Capability.reset()
    end)

    :ok
  end

  defp candidates do
    [%{backend: "snap-local", model: "m"}, %{backend: "snap-cloud", model: "m"}]
  end

  describe "capture/3" do
    test "records every candidate, including ones no attempt will reach" do
      states = RoutingSnapshot.capture(candidates(), [], 30_000)

      assert length(states) == 2
      assert Enum.map(states, & &1["backend"]) == ["snap-local", "snap-cloud"]
      assert Enum.all?(states, & &1["known"])
      assert Enum.all?(states, &is_nil(&1["provider"]))
      assert Enum.all?(states, &(&1["transport_provider"] == "anthropic"))
      assert Enum.all?(states, &(&1["dialect"] == "anthropic"))
    end

    test "records the load a latency-first policy would have decided on" do
      # Without these an alternative policy is unevaluable: "cloud was not
      # chosen" says nothing about whether it should have been.
      lease = InFlight.checkout("snap-local")
      on_exit(fn -> InFlight.checkin(lease) end)

      [local, cloud] =
        RoutingSnapshot.capture(candidates(), [], 30_000, input_tokens: 12_345)

      assert local["inflight"] == 1
      assert local["max_parallel"] == 1
      assert cloud["inflight"] == 0
      assert local["slo_ms"] == 30_000
      assert local["latency_features"]["input_tokens"] == 12_345
      assert local["latency_features"]["queue_depth"] == 1
      assert local["latency_features"]["kv_usage"] == nil
      assert local["analytic_wait_ms"] == local["predicted_wait_ms"]
      assert local["prediction_source"] == "analytic"
    end

    test "distinguishes cannot-serve from was-not-chosen" do
      # `unknown` capability permits everything, so a replay must be
      # able to tell a backend that positively refuses the request from one
      # that simply lost on priority.
      Capability.put("snap-local", "m", [:completion], :verified)

      [local, cloud] = RoutingSnapshot.capture(candidates(), [:tools], 30_000)

      assert local["missing_capability"] == "tools"
      assert local["capability_provenance"] == "verified"

      # Unprobed: permits everything, and says that rather than claiming it can.
      assert cloud["missing_capability"] == nil
      assert cloud["capability_provenance"] == "unknown"
    end

    test "does not advance the saturation latch" do
      # Observing a system must not change it. `Saturation.check/2` mutates
      # the hysteresis state; a snapshot that used it would flip a backend
      # into diversion by the act of recording that it was not diverting.
      {:ok, backend} = Registry.backend("snap-local")

      lease = InFlight.checkout("snap-local")
      on_exit(fn -> InFlight.checkin(lease) end)

      before = Saturation.diverting?("snap-local")
      RoutingSnapshot.capture(candidates(), [], 30_000)

      assert Saturation.diverting?("snap-local") == before
      assert backend.id == "snap-local"
    end

    test "an unknown backend is recorded rather than dropped" do
      [state] = RoutingSnapshot.capture([%{backend: "gone", model: "m"}], [], nil)

      assert state["known"] == false
      assert state["backend"] == "gone"
    end
  end

  describe "outcome serialization" do
    test "diversion carries its numbers, not a sentence" do
      assert RoutingDecision.outcome_to_map({:diverted, 3, 4}) ==
               %{"kind" => "diverted", "inflight" => 3, "limit" => 4}

      assert RoutingDecision.outcome_to_map({:diverted_slo, 9000, 3000}) ==
               %{"kind" => "diverted_slo", "predicted_ms" => 9000, "slo_ms" => 3000}
    end

    test "a misconfiguration is distinguishable from a capacity decision" do
      # These read alike in a log and mean opposite things: one is "buy more
      # hardware", the other is "you forgot an environment variable".
      capacity = RoutingDecision.outcome_to_map({:diverted, 1, 1})

      config =
        RoutingDecision.outcome_to_map(
          {:skipped, {:missing_credential, "anthropic", {:env, "ANTHROPIC_API_KEY"}}}
        )

      assert capacity["kind"] == "diverted"
      assert config["kind"] == "skipped"
      assert config["reason"] == "missing_credential"
    end

    test "every outcome the plug itself produces serializes structurally" do
      # The catchall exists for shapes we have NOT enumerated. These two are
      # produced by the plug (`handle_upstream_error`, `attempt_failure`) and
      # once fell through to it as inspect-strings.
      assert RoutingDecision.outcome_to_map({:saturated, 503}) ==
               %{"kind" => "saturated", "http_status" => 503}

      assert RoutingDecision.outcome_to_map({:connect_error, :timeout}) ==
               %{"kind" => "connect_error", "reason" => "timeout"}
    end

    test "an unenumerated outcome is carried rather than lost" do
      # Open list: a new outcome shape shows up in the data before it shows up
      # in code, which is the order that lets us notice it.
      assert %{"kind" => "other", "detail" => detail} =
               RoutingDecision.outcome_to_map({:something_new, 1, 2, 3})

      assert detail =~ "something_new"
    end
  end
end
