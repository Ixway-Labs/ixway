defmodule Ixway.Gateway.Routing.EscalationTest do
  use ExUnit.Case, async: false

  alias Ixway.Gateway.Routing.Escalation
  alias Ixway.Gateway.Routing.Escalation.Cache

  @efficient %{backend: "local", model: "efficient"}
  @capable %{backend: "cloud", model: "capable"}

  setup do
    opts = [model: "judge", prompt_file: "priv/routing/escalation/prompt.md", call: :deferred]
    assert :ok = Escalation.validate_opts(opts)
    Cache.reset()
    Cache.ready()
    on_exit(fn -> Cache.reset() end)

    context = %{
      session_id: Ecto.UUID.generate(),
      key_role: nil,
      intent: %{name: "ixway/escalate", mode: :shadow, targets: [@efficient, @capable]},
      candidate_states: [
        %{"backend" => "local", "model" => "efficient", "capability_class" => "standard"},
        %{"backend" => "cloud", "model" => "capable", "capability_class" => "frontier"}
      ]
    }

    %{opts: opts, context: context}
  end

  test "initial efficient policy is explicit, then latches to capable", %{
    opts: opts,
    context: ctx
  } do
    assert {:ranked, [@efficient, @capable], initial} =
             Escalation.rank(ctx, [@capable, @efficient], opts)

    assert initial.decision_source == :initial_efficient
    assert initial.fallback == nil
    revision = Escalation.revision(ctx.intent, opts)
    Cache.put(ctx.session_id, ctx.intent.name, revision, %{judgment_id: "first"})
    Cache.put(ctx.session_id, ctx.intent.name, revision, %{judgment_id: "late"})

    assert {:ranked, [@capable, @efficient], latched} =
             Escalation.rank(ctx, [@efficient, @capable], opts)

    assert latched.feature_values.judgment_id == "first"
    assert latched.verdict == :capable

    assert {:ranked, [@capable, @efficient], _} =
             Escalation.replay(
               Jason.decode!(Jason.encode!(latched)),
               ctx,
               [@efficient, @capable],
               opts
             )
  end

  test "off and internal-role requests stand aside", %{opts: opts, context: ctx} do
    assert :fallback = Escalation.rank(ctx, [@efficient], Keyword.delete(opts, :call))
    assert :fallback = Escalation.rank(%{ctx | key_role: "routing"}, [@efficient], opts)
    assert :fallback = Escalation.rank(%{ctx | session_id: nil}, [@efficient], opts)
  end

  test "a missing tier and an unready cache are recorded fallbacks", %{opts: opts, context: ctx} do
    assert {:ranked, [@capable], replay} = Escalation.rank(ctx, [@capable], opts)
    assert replay.fallback == :tier_unavailable
    Cache.reset()
    assert {:ranked, _, replay} = Escalation.rank(ctx, [@capable, @efficient], opts)
    assert replay.fallback == :state_unavailable
  end

  test "mode, pool and epoch changes invalidate old latches", %{opts: opts, context: ctx} do
    revision = Escalation.revision(ctx.intent, opts)
    refute revision == Escalation.revision(%{ctx.intent | mode: :enforce}, opts)
    refute revision == Escalation.revision(%{ctx.intent | targets: [@capable]}, opts)
    refute revision == Escalation.revision(ctx.intent, Keyword.put(opts, :epoch, "next"))

    refute Escalation.revision(ctx.intent, opts, "key-one") ==
             Escalation.revision(ctx.intent, opts, "key-two")
  end

  test "cannot replay another strategy or an unavailable decision", %{opts: opts, context: ctx} do
    assert :fallback = Escalation.replay(%{}, ctx, [@efficient], opts)

    assert :fallback =
             Escalation.replay(
               %{"strategy" => "escalation", "fallback" => "cold"},
               ctx,
               [@efficient],
               opts
             )
  end
end
