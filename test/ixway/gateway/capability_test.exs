defmodule Ixway.Gateway.CapabilityTest do
  @moduledoc """
  Capability descriptors on (model × backend), with provenance.

  The rule under test is that **unknown never means "cannot"**. Most pairs
  are unprobed, so treating silence as incapability would route around
  nearly every backend, and the symptom would present as a capacity problem
  rather than a missing descriptor — the hardest kind of bug to find,
  because everything looks like it is working as designed.

  Async, though `Capability.reset/0` clears a node-global ETS table: it is
  seeded per test module rather than accumulated (see `Ixway.GlobalStateTest`),
  and every other module that writes or routes on it is `async: false`, so
  nothing overlaps these tests. Re-check if a Capability reader goes async.
  """

  use ExUnit.Case, async: true

  alias Ixway.Gateway.Capability

  setup do
    Capability.reset()
    on_exit(&Capability.reset/0)
    :ok
  end

  test "an unprobed pair is unknown, and unknown permits everything" do
    assert %{provenance: :unknown} = Capability.describe("b", "m")

    assert Capability.supports?("b", "m", :tools)
    assert Capability.supports?("b", "m", :vision)
  end

  test "a positive descriptor that omits a capability is a refusal" do
    # This is the only thing that blocks: the engine was asked and said no.
    Capability.put("ollama", "gemma4:12b", [:completion, :tools], :verified)

    assert Capability.supports?("ollama", "gemma4:12b", :tools)
    refute Capability.supports?("ollama", "gemma4:12b", :vision)
  end

  test "capability is per (model x backend), not per model" do
    # The same weights on two engines differ — one build has vision compiled
    # in, the other does not. That is why backends are first-class.
    Capability.put("engine-a", "shared-model", [:completion, :vision], :verified)
    Capability.put("engine-b", "shared-model", [:completion], :verified)

    assert Capability.supports?("engine-a", "shared-model", :vision)
    refute Capability.supports?("engine-b", "shared-model", :vision)
  end

  test "declared and verified are both trusted but distinguishable" do
    Capability.put("b", "declared-model", [:tools], :declared)
    Capability.put("b", "probed-model", [:tools], :verified)

    assert %{provenance: :declared} = Capability.describe("b", "declared-model")
    assert %{provenance: :verified} = Capability.describe("b", "probed-model")
  end

  test "capability class is separate from provider reasoning effort" do
    Capability.put("b", "frontier-model", [:tools], :declared, :frontier)

    assert %{class: :frontier, provenance: :declared} =
             Capability.describe("b", "frontier-model")

    assert Capability.class?("b", "frontier-model", :frontier)
    refute Capability.class?("b", "frontier-model", :standard)
  end

  test "a verified engine probe updates technical features without erasing a declared quality class" do
    Capability.put("probe-class", "model", [:completion, :tools], :declared, :frontier)
    Capability.put_verified("probe-class", "model", [:completion, :vision])

    assert %{class: :frontier, provenance: :verified} =
             Capability.describe("probe-class", "model")

    assert Capability.class_at_least?("probe-class", "model", :frontier)
    assert Capability.supports?("probe-class", "model", :vision)
    refute Capability.supports?("probe-class", "model", :tools)
    Capability.put_verified("probe-unknown", "model", [:completion])
    assert %{class: nil, provenance: :verified} = Capability.describe("probe-unknown", "model")
  end

  describe "the :observed provenance (ADR-0083 decision 3)" do
    test "put_observed/2 notes an unclassed pair where none was described" do
      assert :ok = Capability.put_observed("cloud-anthropic", "claude-fable-5-1")

      assert %{provenance: :observed, class: nil, capabilities: capabilities} =
               Capability.describe("cloud-anthropic", "claude-fable-5-1")

      assert MapSet.size(capabilities) == 0
    end

    test "an operator's declaration is never downgraded to observed" do
      # The whole point: a client sending a model name must not be able to
      # erase what the operator wrote down about it.
      Capability.put("b", "m", [:completion, :tools], :declared, :frontier)

      assert :ok = Capability.put_observed("b", "m")

      assert %{provenance: :declared, class: :frontier} = Capability.describe("b", "m")
      assert Capability.supports?("b", "m", :tools)
    end

    test "a probe is never downgraded either" do
      Capability.put("b", "m", [:completion], :verified, :standard)

      assert :ok = Capability.put_observed("b", "m")

      assert %{provenance: :verified, class: :standard} = Capability.describe("b", "m")
    end

    test "an observed pair carries no class, so both class checks refuse it" do
      # `:observed` answers "does ixway know this model exists" and nothing
      # else. The OSS core never invents a capability class, so a floor
      # cannot be satisfied by one.
      Capability.put_observed("b", "m")

      for class <- Capability.class_order() do
        refute Capability.class?("b", "m", class)
        refute Capability.class_at_least?("b", "m", class)
      end
    end

    test "an observed pair is still permitted, because it is silence and not a refusal" do
      # The empty capability set must not read as "cannot": serving a new
      # model once would then be the thing that stops it being served again.
      Capability.put_observed("b", "m")

      assert Capability.supports?("b", "m", :tools)
      assert Capability.supports?("b", "m", :vision)
    end

    test "put/5 still refuses to write an observed descriptor" do
      # Dispatched dynamically on purpose: the guard is narrow enough that the
      # type checker rejects the direct call at compile time, which is the
      # behaviour under test and not something to route around by widening it.
      assert_raise FunctionClauseError, fn ->
        # credo:disable-for-next-line Credo.Check.Refactor.Apply
        apply(Capability, :put, ["b", "m", [:tools], :observed, :frontier])
      end
    end
  end

  describe "what a request actually requires" do
    test "tools are required only when tools are present and non-empty" do
      assert Capability.required(%{"tools" => [%{"name" => "f"}]}) == [:tools]
      assert Capability.required(%{"tools" => []}) == []
      assert Capability.required(%{}) == []
    end

    test "an image block requires vision" do
      body = %{
        "messages" => [
          %{"role" => "user", "content" => [%{"type" => "image", "source" => %{}}]}
        ]
      }

      assert Capability.required(body) == [:vision]
    end

    test "sampling knobs are not capabilities" do
      # A backend that ignores temperature degrades; it does not fail. Routing
      # around degradations would cost far more than it saves.
      assert Capability.required(%{"temperature" => 0.9, "top_p" => 0.1}) == []
    end
  end

  describe "replace_declared/1" do
    @declared %{
      backend: "cap-reload-backend",
      model: "cap-reload-model",
      capabilities: [:tools],
      class: :standard
    }

    # Every topology reload replaces the declarations. Deleting them all
    # first and then re-putting them opened a window where a declared pair
    # read `:unknown` — which means "yes" to every capability, so a request
    # needing one the pair lacks could route to it.
    test "a declared pair never reads as unknown while the declarations are replaced" do
      Capability.replace_declared([@declared])

      reader = Task.async(fn -> count_unknown_reads(0) end)

      for _ <- 1..3_000, do: Capability.replace_declared([@declared])

      send(reader.pid, :stop)
      assert Task.await(reader) == 0
    end

    test "prunes a pair no longer declared and keeps a verified probe" do
      Capability.replace_declared([@declared, %{@declared | model: "cap-reload-dropped"}])
      Capability.put("cap-reload-backend", "cap-reload-probed", [:vision], :verified)

      Capability.replace_declared([@declared])

      assert Capability.describe("cap-reload-backend", "cap-reload-dropped").provenance ==
               :unknown

      assert Capability.describe("cap-reload-backend", "cap-reload-probed").provenance ==
               :verified

      assert Capability.describe("cap-reload-backend", "cap-reload-model").provenance ==
               :declared
    end
  end

  defp count_unknown_reads(misses) do
    receive do
      :stop -> misses
    after
      0 ->
        %{provenance: provenance} = Capability.describe("cap-reload-backend", "cap-reload-model")
        count_unknown_reads(misses + if(provenance == :unknown, do: 1, else: 0))
    end
  end
end
