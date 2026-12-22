defmodule Ixway.Shape.FailOpenCacheCostTest.DeadlineFamily do
  @moduledoc false
  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :deadline_squeeze

  @impl true
  defdelegate applicable?(value, kind), to: Ixway.ShapeTestFamily

  @impl true
  def shape(value, kind) do
    # Only this fixture's test process registers the gate. The result stays
    # the same; the blocked turn cannot race to completion before yield/2.
    if Process.whereis(__MODULE__), do: receive(do: (:release -> :ok))
    Ixway.ShapeTestFamily.shape(value, kind)
  end
end

defmodule Ixway.Shape.FailOpenCacheCostTest do
  @moduledoc """
  What fail-open costs the prompt cache — characterised, because it is a
  residual rather than a bug, and an undocumented residual is how it gets
  read as safe.

  The shaping claim is that ixway is never the cause of a prompt-cache miss:
  the verdict for a block is a pure function of its bytes and the static
  family list, so a block shaped on turn N forwards byte-identically on turn
  N+k. That holds while shaping *succeeds*. It does not hold when shaping
  fails open. A deadline miss, an open breaker, or a family that raised all
  forward the client's **original** bytes — and for a session whose earlier
  turns went upstream shaped, the original bytes are a different prefix, so
  the turn misses the cache, and the turn after it shapes again and misses a
  second time against the prefix the miss just installed.

  Availability is right to win that trade: a request must never fail because
  a compressor did. What the tests below pin is the price, so the ways of
  not paying it stay visible:

    * the per-family ceiling (`Ixway.Shape.block_ceiling/1`) turns the common
      cause — a block too large for the deadline — into a **decline**, which
      is pure, memoized and identical on every turn and every node;
    * `Ixway.Shape.Sessions` keeps a session on one arm, so the operator's
      switch cannot flip it mid-conversation;
    * what is left is a genuinely broken or genuinely overloaded node, which
      is what the breaker is for, and `mix ixway.audit`'s arm-stickiness and
      chain-continuity checks are what report it after the fact.
  """

  use ExUnit.Case, async: false

  alias Ixway.Shape
  alias Ixway.Shape.{Breaker, Cache, Result, Sessions}
  alias Ixway.Shape.FailOpenCacheCostTest.DeadlineFamily
  alias Ixway.ShapingSettings

  @session %{id: "fail-open-cost", source: "client_header", agent_id: nil, parent: nil}

  defp body do
    ~s({"model":"m","messages":[) <>
      ~s({"role":"assistant","content":[{"type":"tool_use","id":"t","name":"x","input":{}}]},) <>
      ~s({"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"a  b    c"}]}) <>
      ~s(],"max_tokens":8})
  end

  defp turn, do: Shape.apply(body(), :chat, @session, nil)

  setup do
    original = Application.fetch_env(:ixway, Ixway.Shape)
    Breaker.reset()
    Cache.clear()
    Sessions.reset()
    ShapingSettings.reset()
    ShapingSettings.enable()

    on_exit(fn ->
      Breaker.reset()
      Cache.clear()
      Sessions.reset()
      ShapingSettings.reset()

      case original do
        {:ok, value} -> Application.put_env(:ixway, Ixway.Shape, value)
        :error -> Application.delete_env(:ixway, Ixway.Shape)
      end
    end)

    :ok
  end

  test "an open breaker forwards a shaped session's original bytes: two cache misses" do
    Application.put_env(:ixway, Ixway.Shape,
      families: [Ixway.ShapeTestFamily],
      breaker_threshold: 1
    )

    # Turn 1 — shaping succeeds. These are the bytes the provider caches.
    assert %Result{outcome: :shaped, body: shaped} = turn()
    refute shaped == body()

    # Something unrelated to this session trips the node's breaker.
    Breaker.record_failure()

    # Turn 2 — same session, same conversation, different bytes upstream.
    assert %Result{outcome: :breaker_open, body: unshaped} = turn()
    assert unshaped == body()

    refute unshaped == shaped,
           "the session's forwarded prefix changed mid-conversation — a cache miss"

    # Turn 3 — the breaker clears and the session flips back, missing again
    # against the prefix turn 2 installed.
    Breaker.reset()
    assert %Result{outcome: :shaped, body: reshaped} = turn()
    assert reshaped == shaped
    refute reshaped == unshaped
  end

  test "a missed deadline does the same, for the one turn that missed it" do
    Application.put_env(:ixway, Ixway.Shape,
      families: [DeadlineFamily],
      deadline_ms: 50,
      breaker_threshold: 50
    )

    assert %Result{outcome: :shaped, body: shaped} = turn()

    Application.put_env(:ixway, Ixway.Shape,
      families: [DeadlineFamily],
      deadline_ms: 0,
      breaker_threshold: 50
    )

    assert Shape.deadline_ms() == 0
    Cache.clear()

    # A zero-ms poll can accept an already finished task. Hold this turn's
    # worker unfinished until the fail-open boundary kills it instead.
    Process.register(self(), DeadlineFamily)

    unshaped =
      try do
        assert %Result{outcome: :timeout, body: unshaped} = turn()
        assert unshaped == body()
        unshaped
      after
        Process.unregister(DeadlineFamily)
      end

    refute unshaped == shaped,
           "a single missed deadline changes the prefix this session sends upstream"

    Application.put_env(:ixway, Ixway.Shape,
      families: [DeadlineFamily],
      deadline_ms: 50,
      breaker_threshold: 50
    )

    assert %Result{outcome: :shaped, body: ^shaped} = turn()
  end

  test "a block too large for the deadline is declined instead, which does not have that cost" do
    # The decline is a function of the block's bytes and the family list, so
    # it is the same on every turn: the session forwards one prefix, always.
    # This is the difference the per-family ceiling buys.
    Application.put_env(:ixway, Ixway.Shape, families: [Ixway.Shape.Families.Compaction])

    rows = for i <- 1..1200, do: %{"id" => i, "name" => "worker-#{i}", "ok" => rem(i, 2) == 0}
    text = Jason.encode!(rows)

    raw =
      Jason.encode!(%{
        "model" => "m",
        "max_tokens" => 8,
        "messages" => [
          %{
            "role" => "user",
            "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => text}]
          }
        ]
      })

    bodies =
      for _turn <- 1..5 do
        Cache.clear()
        Shape.apply(raw, :chat, @session, nil).body
      end

    assert Enum.uniq(bodies) == [raw]
    assert Breaker.failures() == 0
  end
end
