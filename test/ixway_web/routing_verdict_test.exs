defmodule IxwayWeb.RoutingVerdictTest do
  @moduledoc """
  A recorded routing decision read back as a sentence.

  The decisions here are in the shape `gateway_requests.routing_decision`
  holds them — string keys, JSON values — because that is what every page
  reads. One case builds the in-memory struct and serializes it with
  `Ixway.Gateway.RoutingDecision.to_map/1`, so the atom-keyed shape a caller
  may hold before settlement reads the same way.

  The semantics under test are the router's, not ours: a strategy whose
  replay carries a `fallback` did not decide even when the decision records
  `reason: "strategy"` (ADR-0088), an enforced ranking that matched declared
  order still decided (ADR-0081 decision 4), and a strategy that stands aside
  is recorded as `declined`.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.RoutingDecision
  alias IxwayWeb.RoutingVerdict

  @local %{"backend" => "local", "model" => "small"}
  @cloud %{"backend" => "cloud", "model" => "gpt-x"}

  test "readers see the actual failure fallback and its cost coverage" do
    decision =
      intent_decision(%{
        "feature_values" => %{
          "conditional_fallbacks" => %{"safety" => @cloud},
          "fallback_activations" => [
            %{"trigger" => "safety", "from" => @local, "target" => @cloud}
          ],
          "refusal_attempts" => [%{"target" => @local, "usage" => nil}]
        }
      })

    assert RoutingVerdict.verdict(decision) =~ "safety refusal: local/small → cloud/gpt-x"

    assert {"Failure fallback", _} =
             Enum.find(RoutingVerdict.fields(decision), &(elem(&1, 0) == "Failure fallback"))

    assert {"Refusal charges", "Usage retained per attempt; combined cost unallocated"} in RoutingVerdict.fields(
             decision
           )

    assert RoutingVerdict.fallback_role(decision, @cloud) == "safety fallback only"
    assert RoutingVerdict.fallback_role(decision, @local) == nil
    assert RoutingVerdict.outcome_label(%{"kind" => "provider_refusal"}) == "Safety refusal"
  end

  defp intent_decision(overrides) do
    Map.merge(
      %{
        "resolved_via" => "intent",
        "intent" => "ixway/auto",
        "requested_model" => "ixway/auto",
        "reason" => "declared_order",
        "fallback" => nil,
        "constraints" => %{"capability" => "standard", "residency" => "any"},
        "candidate_states" => [@local, @cloud],
        "candidates" => [@local, @cloud],
        "selected" => @local,
        "strategy" => nil,
        "attempts" => [],
        "excluded" => []
      },
      overrides
    )
  end

  defp strategy(module, mode, ranked, replay, agrees) do
    %{
      "module" => "Ixway.Gateway.Routing." <> module,
      "mode" => mode,
      "ranked" => ranked,
      "replay" => replay,
      "agrees" => agrees
    }
  end

  describe "an enforced strategy that decided" do
    test "names the strategy and the target it chose over declared order" do
      decision =
        intent_decision(%{
          "reason" => "strategy",
          "candidates" => [@cloud, @local],
          "selected" => @cloud,
          "strategy" =>
            strategy("Capability", "enforce", [@cloud, @local], %{"fallback" => nil}, true)
        })

      assert RoutingVerdict.verdict(decision) ==
               "Strategy Capability chose cloud/gpt-x over the declared order"

      assert RoutingVerdict.summarize(decision).tone == :decided
    end

    test "a ranking that matched declared order is still the strategy deciding" do
      decision =
        intent_decision(%{
          "reason" => "strategy",
          "strategy" => strategy("Stage", "enforce", [@local, @cloud], %{"fallback" => nil}, true)
        })

      assert RoutingVerdict.verdict(decision) ==
               "Strategy Stage kept the declared order (local/small)"

      assert RoutingVerdict.summarize(decision).tone == :decided
    end
  end

  describe "a strategy that did not decide" do
    test "declined is its own answer, and names why for Capability" do
      decision =
        intent_decision(%{
          "strategy" =>
            strategy("Capability", "enforce", [@local, @cloud], %{"fallback" => "declined"}, true)
        })

      verdict = RoutingVerdict.verdict(decision)

      assert verdict ==
               "Declined: not every candidate has a capability score yet; used declared order"

      assert RoutingVerdict.summarize(decision).tone == :declined
    end

    test "a ranking with a fallback is not a decision, even stamped reason strategy" do
      # Enforce mode stamps `reason: "strategy"` on any `{:ranked, …}`
      # return; the replay's `fallback` is what says nobody decided, and the
      # router put the requested-class floor back because of it.
      decision =
        intent_decision(%{
          "reason" => "strategy",
          "constraints" => %{
            "capability" => "frontier",
            "capability_source" => "requested_model",
            "requested_tier" => "hint",
            "requested_class" => "frontier",
            "floor_reinstated" => "no_cached_verdict"
          },
          "strategy" =>
            strategy(
              "External",
              "enforce",
              [@local, @cloud],
              %{"fallback" => "no_cached_verdict"},
              true
            )
        })

      assert RoutingVerdict.verdict(decision) ==
               "Fell back to declared order (advisory cache cold); requested-tier floor reinstated"

      summary = RoutingVerdict.summarize(decision)
      assert summary.tone == :fallback
      refute summary.headline =~ "chose"
    end

    test "a strategy that raised reads as an error, never as inspected Elixir" do
      decision =
        intent_decision(%{
          "strategy" =>
            strategy(
              "Classifier",
              "enforce",
              [@local, @cloud],
              %{"fallback" => %{"kind" => "raised", "exception" => "RuntimeError"}},
              true
            )
        })

      verdict = RoutingVerdict.verdict(decision)
      assert verdict == "Fell back to declared order (the strategy raised an error)"
      refute verdict =~ "%{"
    end

    test "privacy mode names itself as the reason" do
      decision =
        intent_decision(%{
          "strategy" =>
            strategy(
              "Classifier",
              "enforce",
              [@local, @cloud],
              %{"fallback" => "privacy_mode"},
              true
            )
        })

      assert RoutingVerdict.verdict(decision) ==
               "Fell back to declared order (privacy mode keeps this traffic from judges and routers)"
    end
  end

  describe "shadow mode records what would have happened" do
    test "a disagreement names both targets" do
      decision =
        intent_decision(%{
          "strategy" =>
            strategy("Capability", "shadow", [@cloud, @local], %{"fallback" => nil}, false)
        })

      assert RoutingVerdict.verdict(decision) ==
               "Shadow: Capability would have sent cloud/gpt-x; declared order sent local/small"

      assert RoutingVerdict.summarize(decision).tone == :shadow
    end

    test "an agreement says so" do
      decision =
        intent_decision(%{
          "strategy" => strategy("Stage", "shadow", [@local, @cloud], %{"fallback" => nil}, true)
        })

      assert RoutingVerdict.verdict(decision) ==
               "Shadow: Stage would have sent the same target (local/small)"
    end
  end

  describe "the policy that chose the routing profile" do
    test "an override names the level and the key default it displaced" do
      decision =
        intent_decision(%{
          "resolved_via" => "unit_default_intent",
          "constraints" => %{
            "capability" => "standard",
            "policy" => %{
              "level" => "unit",
              "override" => true,
              "displaced" => %{"level" => "key_default", "intent" => "ixway/cheap"}
            }
          }
        })

      assert RoutingVerdict.verdict(decision) ==
               "Used the routing profile's declared order; sent to local/small; " <>
                 "the key's routing profile default (ixway/cheap) overridden by unit policy"
    end

    test "an override that displaced nothing still reads as one" do
      decision =
        intent_decision(%{
          "resolved_via" => "principal_default_intent",
          "constraints" => %{"policy" => %{"level" => "principal", "override" => true}}
        })

      assert RoutingVerdict.verdict(decision) =~
               "routing profile default overridden by person policy"
    end

    test "an ordinary default names where the profile came from" do
      decision = intent_decision(%{"resolved_via" => "key_default_intent"})
      assert RoutingVerdict.verdict(decision) =~ "routing profile from the key's default"
    end
  end

  test "a session pin wins the headline and keeps the strategy's pick as a note" do
    decision =
      intent_decision(%{
        "reason" => "session_pin",
        "selected" => @local,
        "strategy" =>
          strategy("Capability", "enforce", [@cloud, @local], %{"fallback" => nil}, false)
      })

    assert RoutingVerdict.verdict(decision) ==
             "Kept this session on its first backend, local/small; " <>
               "strategy Capability chose cloud/gpt-x over the declared order"
  end

  test "an explicit model and an alias read without strategy vocabulary" do
    explicit = %{
      "resolved_via" => "explicit",
      "reason" => "explicit_model",
      "requested_model" => "claude-x",
      "selected" => %{"backend" => "anthropic", "model" => "claude-x"}
    }

    assert RoutingVerdict.verdict(explicit) ==
             "Model named directly; sent to anthropic/claude-x"

    alias_decision = %{
      "resolved_via" => "alias",
      "reason" => "declared_order",
      "requested_model" => "fast",
      "selected" => @local
    }

    assert RoutingVerdict.verdict(alias_decision) ==
             "Alias fast: tried its targets in declared order; sent to local/small"
  end

  test "nothing recorded is said plainly" do
    assert RoutingVerdict.verdict(nil) == "No routing decision recorded"
  end

  test "an atom-keyed decision straight from the struct reads the same" do
    decision =
      %RoutingDecision{
        resolved_via: :intent,
        intent: "ixway/auto",
        reason: :strategy,
        constraints: %{capability: :standard},
        candidate_states: [%{"backend" => "local", "model" => "small"}],
        candidates: [%{backend: "cloud", model: "gpt-x"}],
        selected: %{backend: "cloud", model: "gpt-x"},
        strategy: %{
          module: "Ixway.Gateway.Routing.Capability",
          mode: :enforce,
          replay: %{fallback: nil},
          ranked: [%{backend: "cloud", model: "gpt-x"}],
          agrees: true
        }
      }
      |> RoutingDecision.to_map()

    assert RoutingVerdict.verdict(decision) ==
             "Strategy Capability chose cloud/gpt-x over the declared order"
  end

  describe "fields/1, the definition list" do
    test "a model's reasoning default reads as applied or not applied, with why" do
      applied =
        intent_decision(%{
          "feature_values" => %{
            "reasoning_default" => %{
              "applied" => %{
                "effort" => "medium",
                "thinking" => "enabled",
                "budget_tokens" => 4096
              }
            }
          }
        })

      assert Map.new(RoutingVerdict.fields(applied))["Reasoning default"] ==
               "applied: medium · thinking on, 4096 tokens"

      skipped =
        intent_decision(%{
          "feature_values" => %{"reasoning_default" => %{"skipped" => "client_set"}}
        })

      assert Map.new(RoutingVerdict.fields(skipped))["Reasoning default"] ==
               "not applied: the request set its own"

      refute Map.has_key?(
               Map.new(RoutingVerdict.fields(intent_decision(%{}))),
               "Reasoning default"
             )
    end

    test "a stored-response refusal says what the client was not told" do
      label = fn refusal ->
        decision = intent_decision(%{"feature_values" => %{"stored_response_refusal" => refusal}})
        Map.new(RoutingVerdict.fields(decision))["Stored response"]
      end

      assert label.(%{"reason" => "other_project", "reference" => "item"}) ==
               "refused: an input item names state another project created"

      assert label.(%{"reason" => "other_project", "reference" => "previous_response_id"}) ==
               "refused: previous_response_id names state another project created"

      assert label.(%{"reason" => "other_project", "reference" => "comparison_response_id"}) ==
               "refused: comparison_response_id names state another project created"

      assert label.(%{}) == "refused"
      assert label.(nil) == nil
    end

    test "profile, strategy, mode, reason, fallback and constraints read as prose" do
      decision =
        intent_decision(%{
          "reason" => "strategy",
          "constraints" => %{
            "capability" => "frontier",
            "capability_source" => "requested_model",
            "residency" => "local_only",
            "slo_ms" => 2000,
            "required_capabilities" => ["tools", "vision"],
            "requested_tier" => "hint",
            "requested_class" => "frontier",
            "floor_reinstated" => "declined"
          },
          "strategy" =>
            strategy("Capability", "enforce", [@local, @cloud], %{"fallback" => "declined"}, true)
        })

      fields = Map.new(RoutingVerdict.fields(decision))

      assert fields["Routing profile"] == "ixway/auto"
      assert fields["Strategy"] == "Capability"
      assert fields["Mode"] == "Enforce: the strategy's ranking is what gets sent"
      assert fields["Reason"] == "Strategy ranking"

      assert fields["Fallback"] ==
               "Declined: not every candidate has a capability score yet; " <>
                 "requested-tier floor reinstated"

      assert fields["Constraints"] ==
               "quality at least Frontier (raised by the requested model); " <>
                 "local engines only; first byte within 2.0s; needs tools, vision; " <>
                 "requested model's tier (Frontier) treated as a hint"

      assert fields["Selected"] == "local/small"
    end

    # ADR-0271: an observe-only request's decision says nothing was imposed.
    test "an observe-only decision says so among its constraints" do
      fields =
        %{
          "resolved_via" => "explicit",
          "reason" => "explicit_model",
          "constraints" => %{"observe_only" => true},
          "selected" => @local
        }
        |> RoutingVerdict.fields()
        |> Map.new()

      assert fields["Constraints"] == "observe only: passed through unchanged"
    end

    test "a decision with no strategy says so rather than leaving blanks" do
      fields =
        %{"resolved_via" => "explicit", "reason" => "explicit_model", "selected" => @local}
        |> RoutingVerdict.fields()
        |> Map.new()

      assert fields["Routing profile"] == "None: the model was named directly"
      assert fields["Strategy"] == "None"
      assert fields["Fallback"] == "None"
    end
  end

  describe "attempts and exclusions" do
    test "outcome kinds are words, and unknown kinds are humanized" do
      assert RoutingVerdict.outcome_label(%{"kind" => "upstream_error"}) == "Upstream error"
      assert RoutingVerdict.outcome_label(%{"kind" => "diverted_slo"}) == "Diverted (SLO)"
      assert RoutingVerdict.outcome_label(%{"kind" => "no_such_kind"}) == "No such kind"
    end

    test "an SLO diversion reads both figures in the dashboard's duration spelling" do
      assert RoutingVerdict.outcome_gloss(%{
               "kind" => "diverted_slo",
               "predicted_ms" => 91_500,
               "slo_ms" => 800
             }) == "predicted wait 1m 32s exceeded the 800ms target"
    end

    test "an exclusion names its target and why" do
      assert RoutingVerdict.exclusion_label(%{
               "target" => @cloud,
               "reason" => "capability_class",
               "detail" => "frontier"
             }) == "cloud/gpt-x: below the Frontier quality floor"

      assert RoutingVerdict.exclusion_label(%{"target" => @local, "reason" => "cooldown"}) ==
               "local/small: cooling down after failures"
    end
  end
end
