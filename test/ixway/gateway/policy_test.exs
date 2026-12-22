defmodule Ixway.Gateway.PolicyTest do
  @moduledoc """
  The per-request policy-override seam, connected.

  `Router.route/2` accepted a policy transform and the plug never passed
  one, so `policy_id` was permanently `"default"` and `policy_source` a
  struct default nothing changed. The sidecar holdout rests on that seam
  being live — it is what makes the holdout a config change rather than a
  rewrite — so "the option exists" was not the same as "the seam works".
  """

  use ExUnit.Case, async: false

  alias Ixway.Gateway.{Policy, Registry, Router}
  alias Ixway.Shape
  alias Ixway.Shape.Sessions
  alias Ixway.ShapingSettings

  setup do
    original = Application.get_env(:ixway, Ixway.Gateway, [])

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, original)
      Registry.reload()
    end)

    :ok
  end

  defp configure(extra) do
    base = [
      backends: [
        %{
          id: "local",
          base_url: "http://localhost:1",
          dialect: :anthropic,
          engine: :ollama,
          auth: :none,
          models: ["m"]
        },
        %{
          id: "cloud",
          base_url: "http://localhost:2",
          dialect: :anthropic,
          engine: :cloud,
          auth: :none,
          models: ["m"]
        }
      ],
      aliases: [
        %{name: "m", targets: [%{backend: "local", model: "m"}, %{backend: "cloud", model: "m"}]}
      ]
    ]

    Application.put_env(:ixway, Ixway.Gateway, Keyword.merge(base, extra))
    Registry.reload()
  end

  describe "no policy declared" do
    test "routing is unchanged and tagged oss_default" do
      configure([])

      assert Policy.for_request(nil, "sess-1") == nil
      assert {:ok, decision} = Router.route("m", policy: Policy.for_request(nil, "sess-1"))
      assert decision.policy_id == :default
      assert decision.policy_source == :oss_default
      assert Enum.map(decision.candidates, & &1.backend) == ["local", "cloud"]
    end
  end

  describe "an explicitly requested policy, under operator authority" do
    test "applies its transform and tags the row with its source" do
      configure(policies: [%{id: :local_only, source: :holdout, exclude_engines: [:cloud]}])

      assert {:ok, decision} =
               Router.route("m", policy: Policy.for_request("local_only", "sess-1", :override))

      assert decision.policy_id == :local_only
      assert decision.policy_source == :holdout
      assert Enum.map(decision.candidates, & &1.backend) == ["local"]
      assert Enum.any?(decision.excluded, &(&1.reason == :policy))
    end

    test "an unknown policy name falls back to the default rather than failing" do
      configure(policies: [%{id: :local_only, source: :holdout, exclude_engines: [:cloud]}])

      assert Policy.for_request("no-such-policy", "sess-1") == nil
    end
  end

  describe "an ordinary key's requested policy only narrows" do
    @local %{id: :local_only, source: :holdout, exclude_engines: [:cloud]}
    @free %{id: :free, source: :baseline}
    @unshaped %{id: :unshaped, source: :holdout, shape: false}
    @arm %{id: :arm, source: :holdout}

    test "it cannot escape a local-only default" do
      configure(policies: [@local, @free], default_policy: :local_only)

      assert Policy.resolve("free", "sess-1") == @local
      assert Policy.resolve("free", "sess-1", :narrow) == @local
      assert Policy.resolve("free", "sess-1", :override) == @free

      assert {:ok, decision} = Router.route("m", policy: Policy.for_request("free", "sess-1"))
      assert Enum.map(decision.candidates, & &1.backend) == ["local"]
    end

    test "it cannot leave a sampled holdout or opt a session out of shaping" do
      configure(
        policies: [@local, @free, @unshaped, @arm],
        holdout: %{fraction: 1.0, policy: :arm}
      )

      assert Policy.resolve("unshaped", "sess-1") == @arm
      assert Policy.resolve("free", "sess-1") == @arm
      assert Policy.resolve(nil, "sess-1") == @arm
    end

    test "it adds the requested exclusions and keeps the operator's policy otherwise" do
      configure(policies: [@local, @arm], holdout: %{fraction: 1.0, policy: :arm})

      assert Policy.resolve("local_only", "sess-1") ==
               %{id: :arm, source: :holdout, exclude_engines: [:cloud]}

      assert {:ok, decision} =
               Router.route("m", policy: Policy.for_request("local_only", "sess-1"))

      assert decision.policy_id == :arm
      assert decision.policy_source == :holdout
      assert Enum.map(decision.candidates, & &1.backend) == ["local"]
    end

    test "with no operator policy, only the exclusions apply, under the default source" do
      configure(policies: [@local, @free])

      assert Policy.resolve("local_only", nil) ==
               %{id: :local_only, source: :oss_default, exclude_engines: [:cloud]}

      assert Policy.resolve("free", nil) == nil
      assert Policy.resolve("unshaped", nil) == nil
    end

    test "only an operator-flagged key has override authority" do
      assert Policy.authority(%{policy_override: true}) == :override
      assert Policy.authority(%{policy_override: false}) == :narrow
      assert Policy.authority(%{}) == :narrow
      assert Policy.authority(nil) == :narrow
    end
  end

  describe "holdout sampling" do
    test "a whole session is in or out, never both" do
      # The unit of an A/B test has to be the thing measured. A conversation
      # whose requests flip arms blends its own savings, spans both arms in the
      # prefix chain, and produces a number that survives no audit.
      configure(
        policies: [%{id: :local_only, source: :holdout, exclude_engines: [:cloud]}],
        holdout: %{fraction: 0.5, policy: :local_only}
      )

      for session <- ~w(a b c d e f g h) do
        decisions = for _attempt <- 1..5, do: Policy.for_request(nil, session)
        assert length(Enum.uniq(decisions)) == 1, "session #{session} flipped arms"
      end
    end

    test "the split is neither everything nor nothing" do
      configure(
        policies: [%{id: :local_only, source: :holdout, exclude_engines: [:cloud]}],
        holdout: %{fraction: 0.5, policy: :local_only}
      )

      held =
        1..200
        |> Enum.map(&Policy.for_request(nil, "session-#{&1}"))
        |> Enum.count(&(&1 != nil))

      assert held > 20, "nothing was held out at fraction 0.5"
      assert held < 180, "everything was held out at fraction 0.5"
    end

    test "sessionless traffic is never held out" do
      # It cannot be a stable unit, and sampling it would bias the comparison
      # toward one-shots.
      configure(
        policies: [%{id: :local_only, source: :holdout, exclude_engines: [:cloud]}],
        holdout: %{fraction: 1.0, policy: :local_only}
      )

      assert Policy.for_request(nil, nil) == nil
    end

    test "a generated request id is not mistaken for a stable experiment key" do
      configure(
        policies: [%{id: :guided, source: :sidecar}, %{id: :unguided, source: :holdout}],
        default_policy: :guided,
        holdout: %{fraction: 1.0, policy: :unguided}
      )

      assert Policy.assignment_key(%{id: Ecto.UUID.generate(), source: "generated"}) == nil

      assert Policy.assignment_key(%{id: "terminal-7", source: "client_header"}) ==
               "terminal-7"
    end

    test "the default sidecar arm and its unguided holdout differ only by policy source" do
      configure(
        policies: [
          %{id: :guided, source: :sidecar},
          %{id: :unguided, source: :holdout}
        ],
        default_policy: :guided,
        holdout: %{fraction: 1.0, policy: :unguided}
      )

      assert {:unguided, holdout} = Policy.for_request(nil, "terminal-7")
      assert {:guided, guided} = Policy.for_request(nil, nil)

      assert {:ok, holdout_decision} = Router.route("m", policy: {:unguided, holdout})
      assert {:ok, guided_decision} = Router.route("m", policy: {:guided, guided})

      assert holdout_decision.policy_source == :holdout
      assert guided_decision.policy_source == :sidecar
      assert holdout_decision.candidates == guided_decision.candidates
    end

    test "an explicit request beats sampling" do
      configure(
        policies: [
          %{id: :local_only, source: :holdout, exclude_engines: [:cloud]},
          %{id: :audit, source: :baseline}
        ],
        holdout: %{fraction: 1.0, policy: :local_only}
      )

      assert {:audit, _transform} = Policy.for_request("audit", "sess-1", :override)
    end
  end

  describe "resolve/2 and transform/1 — the split the shaping stage reads" do
    @local_only %{id: :local_only, source: :holdout, exclude_engines: [:cloud]}
    @shaped %{id: :shaped, source: :holdout, shape: true}

    test "resolve/2 returns the explicit policy map, the sampled holdout map, or nil" do
      configure(
        policies: [@local_only, @shaped],
        holdout: %{fraction: 1.0, policy: :local_only}
      )

      assert Policy.resolve("shaped", "sess-1", :override) == @shaped
      assert Policy.resolve(nil, "sess-1") == @local_only
      assert Policy.resolve(nil, nil) == nil
      assert Policy.resolve("no-such-policy", nil) == nil
    end

    test "transform/1 of nil is nil, and of a policy is what for_request/2 returns" do
      configure(policies: [@local_only])

      assert Policy.transform(nil) == nil

      assert {:local_only, transform} =
               Policy.transform(Policy.resolve("local_only", "sess-1", :override))

      assert {:local_only, ^transform} = Policy.for_request("local_only", "sess-1", :override)

      # The same transform routes the same way.
      assert {:ok, decision} = Router.route("m", policy: {:local_only, transform})
      assert decision.policy_source == :holdout
      assert Enum.map(decision.candidates, & &1.backend) == ["local"]
    end

    test "a shape: true policy resolves with the flag intact, explicitly and by sampling" do
      configure(policies: [@shaped], holdout: %{fraction: 1.0, policy: :shaped})

      assert %{shape: true} = Policy.resolve("shaped", "sess-1", :override)
      assert %{shape: true} = Policy.resolve(nil, "sess-1")
    end

    test "the resolved policy arms a client-asserted session and never a generated one" do
      configure(policies: [@shaped], holdout: %{fraction: 1.0, policy: :shaped})
      ShapingSettings.enable()
      Sessions.reset()

      on_exit(fn ->
        ShapingSettings.reset()
      end)

      asserted = %{id: "sess-1", source: "client_header", agent_id: nil, parent: nil}
      generated = %{id: Ecto.UUID.generate(), source: "generated", agent_id: nil, parent: nil}

      policy = Policy.resolve(nil, asserted.id)
      assert Shape.arm(:chat, asserted, policy) == :shape
      assert Shape.arm(:chat, generated, Policy.resolve(nil, generated.id)) == :passthrough

      # Same session, same arm, request after request.
      arms =
        for _attempt <- 1..5,
            do: Shape.arm(:chat, asserted, Policy.resolve(nil, asserted.id))

      assert Enum.uniq(arms) == [:shape]
    end
  end

  describe "configuration validation" do
    test "a malformed experiment fails at reload instead of silently tagging the wrong arm" do
      Application.put_env(:ixway, Ixway.Gateway,
        policies: [%{id: :guided, source: :sidecar}],
        holdout: %{fraction: 0.1, policy: :guided}
      )

      assert_raise ArgumentError, ~r/must have source: :holdout/, fn ->
        Policy.validate!()
      end
    end
  end
end
