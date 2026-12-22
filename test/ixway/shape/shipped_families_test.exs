defmodule Ixway.Shape.ShippedFamiliesTest.ClaimProbe do
  @moduledoc false
  # Claims `:json_array` and tells the test process whenever it is consulted,
  # so a test can assert `Ixway.Shape` did NOT ask it about a block of another
  # classification. Nothing about a *verdict* can show that: the dispatch
  # filter is behaviour-neutral by construction, so the only observable is the
  # work it skips.
  @behaviour Ixway.Shape.Family

  @probe :ixway_shape_claim_probe

  def probe_name, do: @probe

  @impl true
  def family, do: :claim_probe

  @impl true
  def detects, do: :json_array

  @impl true
  def applicable?(value, kind) do
    if pid = Process.whereis(@probe), do: send(pid, {:probe_consulted, kind})
    is_binary(value)
  end

  @impl true
  def shape(value, :string) when is_binary(value), do: {:ok, String.slice(value, 0..9)}
  def shape(_value, _kind), do: :skip
end

defmodule Ixway.Shape.ShippedFamiliesTest do
  @moduledoc """
  `Ixway.Shape.apply/5` driven through the families that actually ship.

  Every other test of the shaping stage configures a test family, which is
  how the stage could dispatch four full classifier runs per block without
  anything going red, and how a mistake in the array-form text extractor
  would turn every array-form block into `:unchanged` with the whole suite
  still green.

  What this file pins:

    * a shipped family folds through the real stage, in both wire forms;
    * the block whose predicted cost overruns the deadline is **declined**,
      deterministically, rather than killed by the deadline — a decline is
      the same answer on every turn, a timeout is a coin flip that changes
      the bytes a session sends upstream;
    * classifying once per block did not change any verdict.
  """

  use ExUnit.Case, async: false

  alias Ixway.Shape
  alias Ixway.Shape.{Breaker, Cache, Result, Sessions}
  alias Ixway.Shape.Families.{Compaction, Diff, Extractive, Log, Sampling, Search}
  alias Ixway.Shape.ShippedFamiliesTest.ClaimProbe
  alias Ixway.ShapingSettings

  @session %{id: "shipped-families", source: "client_header", agent_id: nil, parent: nil}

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

  defp configure(opts) do
    Application.put_env(:ixway, Ixway.Shape, opts)
    Sessions.reset()
    Cache.clear()
  end

  # `rows` uniform maps as a JSON array — what the json_array family folds.
  defp array_text(rows) do
    Jason.encode!(
      for i <- 1..rows, do: %{"id" => i, "name" => "worker-#{i}", "ok" => rem(i, 2) == 0}
    )
  end

  defp log_text(lines) do
    Enum.map_join(1..lines, "\n", fn i ->
      "2026-08-20T10:#{String.pad_leading("#{rem(i, 60)}", 2, "0")}:00 INFO  worker handled #{i}"
    end)
  end

  defp body(content) do
    Jason.encode!(%{
      "model" => "m",
      "max_tokens" => 8,
      "messages" => [
        %{
          "role" => "assistant",
          "content" => [%{"type" => "tool_use", "id" => "t", "name" => "x", "input" => %{}}]
        },
        %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => "t", "content" => content}]
        }
      ]
    })
  end

  defp shape(body), do: Shape.apply(body, :chat, @session, nil)

  describe "a shipped family through the real stage" do
    test "string-form content folds, and the fold is the family's own" do
      # What is forwarded, not the deadline: let the worker finish on a busy runner.
      configure(families: [Compaction], deadline_ms: :timer.seconds(2))
      raw = body(array_text(60))

      assert %Result{outcome: :shaped, blocks: [block]} = result = shape(raw)
      assert block.family == :json_array
      assert block.kind == :string
      assert block.bytes_after < block.bytes_before

      # Lossless: the forwarded text decompacts to exactly the rows sent.
      forwarded = Jason.decode!(result.body)
      text = forwarded["messages"] |> Enum.at(1) |> Map.fetch!("content") |> Enum.at(0)
      assert {:ok, rows} = Compaction.decompact(text["content"])
      assert rows == Jason.decode!(array_text(60))
    end

    test "array-form content folds in place, keeping the block's other members" do
      # The extractor `Ixway.Shape` uses to classify a block has to match the
      # families' own, or an array-form block is silently never offered.
      # What is forwarded, not the deadline: let the worker finish on a busy runner.
      configure(families: [Compaction], deadline_ms: :timer.seconds(2))
      text = array_text(60)

      raw =
        body([
          %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}
        ])

      assert %Result{outcome: :shaped, blocks: [block]} = result = shape(raw)
      assert block.family == :json_array
      assert block.kind == :array

      forwarded = Jason.decode!(result.body)
      content = forwarded["messages"] |> Enum.at(1) |> Map.fetch!("content") |> Enum.at(0)
      assert [%{"type" => "text", "text" => folded, "cache_control" => kept}] = content["content"]
      assert kept == %{"type" => "ephemeral"}
      assert {:ok, _rows} = Compaction.decompact(folded)
    end

    test "a family is not offered a block another family's classification claims" do
      # A log block with only json_array allowlisted: the classifier says
      # :log, Compaction claims :json_array, so it is never asked.
      configure(families: [Compaction])
      assert %Result{outcome: :unchanged} = shape(body(log_text(60)))

      configure(families: [Log])
      assert %Result{outcome: :unchanged, candidates: 1} = shape(body(array_text(60)))
    end

    test "the allowlist's order does not change which family wins" do
      content = array_text(60)

      assert %Result{outcome: :shaped, blocks: [%{family: :json_array}]} =
               forward = configure_and_shape([Compaction, Log], content)

      assert %Result{outcome: :shaped} = reverse = configure_and_shape([Log, Compaction], content)

      assert forward.body == reverse.body
      assert forward.blocks == reverse.blocks
    end

    defp configure_and_shape(families, content) do
      # The comparison measures dispatch order. Let the worker finish on a busy runner.
      configure(families: families, deadline_ms: :timer.seconds(2))
      shape(body(content))
    end
  end

  describe "a block whose predicted cost overruns the deadline" do
    test "is declined rather than killed by the deadline, on every turn" do
      # 60KB of uniform rows measured 22ms against the 20ms deadline before
      # the ceiling existed: a timeout on every turn, never memoized, five in
      # a row latching the breaker for the whole node — and a session that
      # had been forwarding shaped bytes suddenly forwarding the client's.
      configure(families: [Compaction])
      raw = body(array_text(1200))

      assert byte_size(array_text(1200)) > Shape.block_ceiling(Compaction)
      assert byte_size(array_text(1200)) < Shape.max_block_bytes()

      outcomes =
        for _turn <- 1..6 do
          Cache.clear()
          shape(raw).outcome
        end

      assert outcomes == List.duplicate(:unchanged, 6)
      assert Breaker.failures() == 0
      refute Breaker.open?()
    end

    test "the same block folds when the deadline is raised, which is the operator's lever" do
      configure(families: [Compaction], deadline_ms: 20)
      raw = body(array_text(1200))
      assert %Result{outcome: :unchanged} = shape(raw)

      configure(families: [Compaction], deadline_ms: 5_000)
      assert %Result{outcome: :shaped} = shape(raw)
    end

    test "an unaffordable block is declined before it is classified, not after" do
      # The ceiling exists to stop the request paying for a block it will not
      # fold. Applied after the classification it saves almost nothing: the
      # reviewer's case was a 410KB body of four over-ceiling blocks, where
      # four full classifications blew the deadline and latched the breaker
      # even though every block was going to be declined.
      configure(families: [Log])

      prose = String.duplicate("An ordinary paragraph of prose with no structure. ", 2100)
      assert byte_size(prose) > Shape.block_ceiling(Log)

      blocks =
        for i <- 1..4,
            do: %{"type" => "tool_result", "tool_use_id" => "t#{i}", "content" => prose}

      raw =
        Jason.encode!(%{"model" => "m", "messages" => [%{"role" => "user", "content" => blocks}]})

      for _turn <- 1..4 do
        Cache.clear()

        assert %Result{outcome: :unchanged, candidates: 4} =
                 Shape.apply(raw, :chat, @session, nil)
      end

      # The decline itself memoizes — that is what makes it stable across
      # turns — but the classification never ran, which is the point.
      assert Cache.get({:detect, :crypto.hash(:sha256, prose)}) == :miss
      assert Breaker.failures() == 0
    end

    @tag :shaping_timing
    test "a block at a family's ceiling stays inside its CPU budget" do
      # The coefficient predicts work, not the time a shared runner leaves
      # its worker descheduled. An unchanged tree passed this test on the PR
      # and timed out on the shared runner after merge; a wall-clock miss
      # cannot distinguish a cost regression from descheduling. Keep the
      # default deadline's input size and CPU ceiling, measured on the actual
      # shaping worker. Give the test carrier time to survive scheduler
      # stalls; ShapeTest separately checks the real deadline kills a worker
      # and forwards the original bytes. No production deadline is changed.
      for family <- Shape.available_families() do
        configure(families: [family])
        # A lossy family needs the channel on and a key to store for.
        System.put_env("IXWAY_SHAPING_RETRIEVAL", "true")
        Sessions.reset()
        ceiling = Shape.block_ceiling(family)
        budget_us = Shape.deadline_ms() * 1_000

        raw = body(worst_case_text(family, ceiling))
        configure(families: [family], deadline_ms: 5_000)

        {result, cpu_us} = shaping_cpu(raw)
        assert %Result{outcome: outcome} = result

        assert outcome in [:shaped, :unchanged],
               "#{inspect(family)} did not settle a block at its own #{ceiling}-byte " <>
                 "ceiling (#{outcome}); its cost_per_byte_ns no longer describes it"

        assert cpu_us > 0

        assert cpu_us <= budget_us,
               "#{inspect(family)} spent #{cpu_us}us of CPU on its #{ceiling}-byte " <>
                 "ceiling, exceeding the #{budget_us}us budget"
      end
    end

    defp shaping_cpu(raw) do
      session = :trace.session_create(:shape_ceiling_cpu, self(), [])

      try do
        # call_time excludes periods the worker is not scheduled. Only this
        # test's children are traced, and the session is always destroyed.
        assert 1 = :trace.function(session, {Shape, :guarded, 3}, true, [:local, :call_time])
        :trace.process(session, self(), true, [:call, :set_on_spawn])
        result = Shape.apply(raw, :chat, :anthropic, @session, nil, owner: "ceiling-test-key")

        assert {:call_time, [{_worker, 1, seconds, microseconds}]} =
                 :trace.info(session, {Shape, :guarded, 3}, :call_time)

        {result, seconds * 1_000_000 + microseconds}
      after
        :trace.session_destroy(session)
      end
    end

    # The most expensive input each family will actually work on, sized to
    # just under its ceiling — the case its coefficient has to cover.
    defp worst_case_text(Compaction, ceiling), do: sized(&array_text/1, ceiling)

    # Dense prose: every line distinct (nothing for the near-duplicate
    # check to skip), every line salient, so the scorer and the shingle
    # sets do their whole job.
    defp worst_case_text(Extractive, ceiling) do
      sized(
        fn n ->
          Enum.map_join(1..n, "\n", fn i ->
            "line #{i} of module lib/app/mod_#{rem(i, 97)}.ex reports code #{i * 7} after #{rem(i, 13)} retries"
          end)
        end,
        ceiling
      )
    end

    defp worst_case_text(Log, ceiling), do: sized(&log_text/1, ceiling)

    # Records with several numeric columns and an enum: every must-keep
    # detector and the stats run over the whole array.
    defp worst_case_text(Sampling, ceiling) do
      sized(
        fn n ->
          Jason.encode!(
            for i <- 1..n do
              %{
                "id" => i,
                "status" => Enum.at(~w(ok ok ok warn), rem(i, 4)),
                "latency_ms" => 40 + rem(i * 7, 23),
                "bytes" => 1000 + rem(i * 131, 977),
                "host" => "web-#{rem(i, 9)}"
              }
            end
          )
        end,
        ceiling
      )
    end

    defp worst_case_text(Search, ceiling) do
      sized(
        fn n ->
          Enum.map_join(1..n, "\n", fn i -> "lib/ixway/mod#{rem(i, 9)}.ex:#{i}:  match #{i}" end)
        end,
        ceiling
      )
    end

    defp worst_case_text(Diff, ceiling) do
      sized(
        fn n ->
          "diff --git a/x.ex b/x.ex\n--- a/x.ex\n+++ b/x.ex\n@@ -1,4 +1,4 @@\n" <>
            Enum.map_join(1..n, "\n", fn i -> "+added line number #{i} of the hunk" end)
        end,
        ceiling
      )
    end

    # Grow the generator until the encoded span would cross the ceiling, then
    # step back: the ceiling is measured against the JSON span, not the text.
    defp sized(generate, ceiling) do
      Enum.reduce_while(Stream.iterate(50, &round(&1 * 1.3)), generate.(50), fn n, last ->
        text = generate.(n)
        if byte_size(Jason.encode!(text)) >= ceiling, do: {:halt, last}, else: {:cont, text}
      end)
    end

    test "the decline is a memoized verdict, not a recomputation" do
      configure(families: [Compaction])
      raw = body(array_text(1200))

      assert %Result{outcome: :unchanged} = shape(raw)
      before = Cache.size()
      assert before > 0
      assert %Result{outcome: :unchanged} = shape(raw)
      assert Cache.size() == before
    end
  end

  describe "classify-once dispatch" do
    setup do
      Process.register(self(), ClaimProbe.probe_name())
      :ok
    end

    test "a family is not consulted about a block its claim does not match" do
      configure(families: [ClaimProbe])

      # The probe claims :json_array; this block classifies :log.
      assert %Result{outcome: :unchanged} = shape(body(log_text(60)))

      refute_received {:probe_consulted, _kind},
                      "Shape asked a :json_array family about a :log block — the classification " <>
                        "is being run once per family again"
    end

    test "and is consulted about one that does" do
      # What is forwarded, not the deadline: let the worker finish on a busy runner.
      configure(families: [ClaimProbe], deadline_ms: :timer.seconds(2))

      assert %Result{outcome: :shaped} = shape(body(array_text(60)))

      assert_received {:probe_consulted, :string}
    end

    test "a family that claims nothing is always consulted" do
      # The test families key on the value rather than the grammar, and so
      # might a future real one; the filter must not swallow them.
      configure(families: [Ixway.ShapeTestFamily])
      refute function_exported?(Ixway.ShapeTestFamily, :detects, 0)

      assert %Result{outcome: :shaped, blocks: [%{family: :test_squeeze}]} =
               shape(body("a  b    c" <> String.duplicate(" x  y", 200)))
    end

    test "one classification per block, however many families claim differently" do
      # Let the worker finish so the assertion observes classifier memoization.
      configure(families: [Compaction, Log, Search], deadline_ms: :timer.seconds(2))
      text = log_text(60)

      Cache.clear()
      assert %Result{outcome: :unchanged} = shape(body(text))

      # One detection entry for the block, not one per family.
      assert Cache.get({:detect, :crypto.hash(:sha256, text)}) == {:ok, :log}
    end
  end

  describe "the ingress dialect gate" do
    test "a dialect whose body carries no top-level messages is not scanned" do
      configure(families: [Compaction])
      raw = body(array_text(60))

      for dialect <- [:responses, :openai_completions] do
        Sessions.reset()

        assert %Result{arm: :shape, outcome: :no_spans, body: ^raw, candidates: 0} =
                 Shape.apply(raw, :chat, dialect, @session, nil),
               "#{dialect} bodies have no messages array; scanning one can only find nothing"
      end
    end

    test "the arm is still the operator's, so a mixed-dialect session carries one arm" do
      # The gate must not reach `decision/3`: that records the arm for the
      # session's life, and a dialect-dependent arm shows up as a false
      # `mix ixway.audit` stickiness finding.
      configure(families: [Compaction])
      raw = body(array_text(60))

      assert Shape.apply(raw, :chat, :responses, @session, nil).arm == :shape
      assert Shape.apply(raw, :chat, :anthropic, @session, nil).arm == :shape
    end

    test "anthropic and openai_chat are still scanned" do
      # openai_chat is an open ingress for arbitrary OpenAI-compatible
      # clients; declining to scan it would be a bet on a schema we do not
      # control, for no measured gain.
      # What is forwarded, not the deadline: let the worker finish on a busy runner.
      configure(families: [Compaction], deadline_ms: :timer.seconds(2))
      raw = body(array_text(60))

      for dialect <- [:anthropic, :openai_chat] do
        Sessions.reset()
        Cache.clear()
        assert %Result{outcome: :shaped} = Shape.apply(raw, :chat, dialect, @session, nil)
      end
    end

    test "apply/4 still means the anthropic dialect" do
      # What is forwarded, not the deadline: let the worker finish on a busy runner.
      configure(families: [Compaction], deadline_ms: :timer.seconds(2))
      raw = body(array_text(60))
      assert %Result{outcome: :shaped} = Shape.apply(raw, :chat, @session, nil)
    end
  end

  describe "classifying once per block" do
    test "memoizes the classification, and a cold memo reproduces it" do
      text = log_text(60)
      assert Shape.detection(text) == :log
      assert Cache.size() > 0

      Cache.clear()
      assert Shape.detection(text) == :log
    end

    test "leaves the forwarded bytes identical to a run with the memo cleared each turn" do
      # The comparison measures memo determinism, not the deadline: every family
      # classifies this block. Let the worker finish on a busy runner.
      configure(families: Shape.available_families(), deadline_ms: :timer.seconds(2))
      raw = body(array_text(60))

      warm = shape(raw)

      cold =
        for _turn <- 1..3 do
          Cache.clear()
          shape(raw)
        end

      assert warm.outcome == :shaped
      assert Enum.all?(cold, &(&1.body == warm.body))
      assert Enum.all?(cold, &(&1.blocks == warm.blocks))
    end
  end
end
