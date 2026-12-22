defmodule Ixway.ShapeTest.StallFamily do
  @moduledoc false
  # A shaper that burns its deadline: the `shape_stall` seed, as a family.
  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :stall

  @impl true
  def applicable?(_value, _kind), do: true

  @impl true
  def shape(_value, _kind), do: receive(do: (:never -> :unreachable))
end

defmodule Ixway.ShapeTest.RaisingFamily do
  @moduledoc false
  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :raising

  @impl true
  def applicable?(_value, _kind), do: true

  @impl true
  def shape(_value, _kind), do: raise("a family that cannot cope")
end

defmodule Ixway.ShapeTest.InflatingFamily do
  @moduledoc false
  # Returns a strictly longer string: the inflation guard's target.
  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :inflate

  @impl true
  def applicable?(value, :string) when is_binary(value), do: true
  def applicable?(_value, _kind), do: false

  @impl true
  def shape(value, :string), do: {:ok, value <> "!"}
end

defmodule Ixway.ShapeTest.SameSizeFamily do
  @moduledoc false
  # Returns a different string of exactly the same byte length (ASCII input):
  # not smaller, so not applied.
  @behaviour Ixway.Shape.Family

  @impl true
  def family, do: :same_size

  @impl true
  def applicable?(value, :string) when is_binary(value), do: true
  def applicable?(_value, _kind), do: false

  @impl true
  def shape(value, :string), do: {:ok, String.upcase(value)}
end

defmodule Ixway.ShapeTest.ProbeFamily do
  @moduledoc false
  # Squeezes like `Ixway.ShapeTestFamily`, and tells the test process it was
  # consulted — so a test can assert a family did *not* run, which no
  # outcome alone can prove.
  @behaviour Ixway.Shape.Family

  @probe :ixway_shape_test_probe

  def probe_name, do: @probe

  @impl true
  def family, do: :probe

  @impl true
  def applicable?(value, kind) do
    if pid = Process.whereis(@probe), do: send(pid, {:family_consulted, kind})
    kind == :string and String.contains?(value, "  ")
  end

  @impl true
  def shape(value, :string), do: {:ok, String.replace(value, ~r/ {2,}/, " ")}
  def shape(_value, _kind), do: :skip
end

defmodule Ixway.ShapeTest do
  @moduledoc """
  The shaping stage: arm selection, the byte-splice contract, the
  inflation guard, determinism across turns, and fail-open.

  `Ixway.Shape` reads its config from the application env, its breaker
  counters are node-wide, and its memo is one shared table — so this module
  is `async: false`, starts every test from a reset breaker and an empty
  memo, and restores the env it overrides.
  """

  use ExUnit.Case, async: false

  alias Ixway.SessionFixture
  alias Ixway.Shape
  alias Ixway.Shape.{Breaker, Cache, Result, Sessions, Splicer}
  alias Ixway.ShapeTest.{InflatingFamily, ProbeFamily, RaisingFamily, SameSizeFamily, StallFamily}
  alias Ixway.ShapingSettings

  @events [
    [:ixway, :shape, :applied],
    [:ixway, :shape, :timeout],
    [:ixway, :shape, :failed],
    [:ixway, :shape, :breaker_open],
    [:ixway, :shape, :breaker_opened]
  ]

  @client %{id: "sess-shape", source: "client_header", agent_id: nil, parent: nil}
  @metadata %{id: "sess-shape", source: "metadata", agent_id: nil, parent: nil}
  @generated %{id: Ecto.UUID.generate(), source: "generated", agent_id: nil, parent: nil}

  @shape_policy %{id: :shaped, source: :baseline, shape: true}
  @plain_policy %{id: :plain, source: :baseline, shape: false}

  @fixture "cc-2.1.332-subagent-compaction"
  @fixture_turns [6, 7, 8, 9]

  setup do
    original = Application.fetch_env(:ixway, Ixway.Shape)
    handler = {__MODULE__, make_ref()}
    :telemetry.attach_many(handler, @events, &__MODULE__.forward/4, self())

    Breaker.reset()
    Cache.clear()
    Sessions.reset()
    ShapingSettings.reset()
    # The operator switch, on for the whole file; the "arm" describe turns
    # it off where that is the case under test.
    ShapingSettings.enable()

    on_exit(fn ->
      :telemetry.detach(handler)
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

  @doc false
  def forward(event, measurements, metadata, pid), do: send(pid, {event, measurements, metadata})

  # A session's families are fixed at its first request, so a test that
  # reconfigures mid-way starts its sessions over.
  defp configure(opts) do
    Application.put_env(:ixway, Ixway.Shape, opts)
    Sessions.reset()
  end

  defp shape(body), do: Shape.apply(body, :chat, @client, @shape_policy)

  # A request whose first two messages carry double spaces *outside* any
  # tool_result (system string, a text block), then a tool_use, then a user
  # message holding the given tool_result contents in order. Hand-assembled
  # so key order and whitespace are exactly what the assertions read.
  defp body(tool_results) do
    blocks =
      Enum.map_join(tool_results, ",", fn {_kind, value} ->
        ~s({"type":"tool_result","tool_use_id":"t","content":#{Jason.encode!(value)}})
      end)

    ~s({"model":"m","system":"be  terse","messages":[) <>
      ~s({"role":"user","content":[{"type":"text","text":"two  spaces  here"}]},) <>
      ~s({"role":"assistant","content":[{"type":"tool_use","id":"t","name":"x","input":{}}]},) <>
      ~s({"role":"user","content":[#{blocks}]}],"max_tokens":8})
  end

  @squeezable {:string, "a  b    c"}
  @array {:array, [%{"type" => "text", "text" => "array  text  stays"}]}

  # The bytes between spans, first to last, plus the tail: what must reach
  # upstream verbatim.
  defp outside(body, spans) do
    {pieces, cursor} =
      Enum.reduce(spans, {[], 0}, fn %{start: start, len: len}, {acc, cursor} ->
        {[binary_part(body, cursor, start - cursor) | acc], start + len}
      end)

    Enum.reverse([binary_part(body, cursor, byte_size(body) - cursor) | pieces])
  end

  defp content_at(decoded, %{message_index: mi, block_index: bi}) do
    decoded["messages"] |> Enum.at(mi) |> Map.fetch!("content") |> Enum.at(bi)
  end

  describe "arm/3" do
    test "count_tokens is passthrough even on a shaping policy" do
      assert Shape.arm(:count_tokens, @client, @shape_policy) == :passthrough
    end

    test "a generated-id session is passthrough even on a shaping policy" do
      assert Shape.arm(:chat, @generated, @shape_policy) == :passthrough
    end

    test "with the switch on, no policy and a shape: true policy both arm a client-asserted session" do
      assert Shape.arm(:chat, @client, nil) == :shape
      assert Shape.arm(:chat, @client, @shape_policy) == :shape
      assert Shape.arm(:chat, @metadata, @shape_policy) == :shape
    end

    test "a policy with shape: false opts its sessions out — the holdout" do
      assert Shape.arm(:chat, @client, @plain_policy) == :passthrough
    end

    test "with the switch off nothing is shaped, whatever the policy says" do
      ShapingSettings.disable()
      assert Shape.arm(:chat, @client, @shape_policy) == :passthrough
      assert Shape.arm(:chat, @client, nil) == :passthrough
    end

    test "a session keeps its first arm: on waits for the next session, off does not" do
      # Decided passthrough while the switch was off...
      ShapingSettings.disable()
      assert Shape.arm(:chat, @client, nil) == :passthrough

      # ...so turning it on leaves this session alone and arms a new one.
      ShapingSettings.enable()
      assert Shape.arm(:chat, @client, nil) == :passthrough
      fresh = %{@client | id: "sess-fresh-#{System.unique_integer([:positive])}"}
      assert Shape.arm(:chat, fresh, nil) == :shape

      # Off is the kill switch: the armed session is passthrough at once, and
      # its recorded arm resumes when the switch comes back on.
      ShapingSettings.disable()
      assert Shape.arm(:chat, fresh, nil) == :passthrough
      ShapingSettings.enable()

      assert Shape.arm(:chat, fresh, nil) == :shape,
             "a recorded shape arm survives an off-then-on; only sessions decided while off stay passthrough"
    end
  end

  describe "the per-block byte ceiling" do
    test "a block above max_block_bytes is declined and memoized, never offered to a family" do
      # A 365KB log block measured 37ms against the 20ms deadline; a timeout
      # is not memoized, so an oversized block re-sent every turn would time
      # out every turn and latch the breaker. Declining is the verdict.
      configure(families: [Ixway.ShapeTestFamily], max_block_bytes: 1_000)
      huge = String.duplicate("a  b ", 400)
      body = body([{:string, huge}])

      assert %Result{outcome: :unchanged, candidates: 1} = result = shape(body)
      assert result.body == body
      assert Cache.size() == 1
      refute_received {[:ixway, :shape, :timeout], _measurements, _metadata}

      configure(families: [Ixway.ShapeTestFamily], max_block_bytes: 10_000)
      Cache.clear()
      assert %Result{outcome: :shaped} = shape(body)
    end
  end

  describe "apply/4 on the passthrough arm" do
    test "returns the client's own bytes without consulting them" do
      configure(families: [Ixway.ShapeTestFamily])
      body = body([@squeezable])

      # A holdout policy keeps this session off the arm with the switch on.
      assert %Result{arm: :passthrough, outcome: :passthrough, body: ^body, blocks: []} =
               Shape.apply(body, :chat, @client, @plain_policy)

      assert %Result{outcome: :passthrough, body: ^body} =
               Shape.apply(body, :count_tokens, @client, @shape_policy)

      assert %Result{outcome: :passthrough, body: ^body} =
               Shape.apply(body, :chat, @generated, @shape_policy)

      # Not JSON at all, and still passthrough: the arm is decided before
      # anything reads the body.
      assert %Result{arm: :passthrough, outcome: :passthrough, body: "not json {"} =
               Shape.apply("not json {", :chat, @client, @plain_policy)

      assert Cache.size() == 0
      refute_received {[:ixway, :shape, _event], _measurements, _metadata}
    end

    test "the envelope form carries no forwarded_body" do
      result = Shape.apply(body([@squeezable]), :chat, @client, @plain_policy)

      refute Result.changed?(result)

      assert Result.to_envelope(result) == %{
               arm: :passthrough,
               outcome: :passthrough,
               blocks: [],
               candidates: 0,
               elapsed_us: 0,
               forwarded_body: nil
             }
    end
  end

  describe "the shape arm with no families configured" do
    setup do
      configure(families: [])
      :ok
    end

    test "a body with no tool_results is :no_spans and forwards the same bytes" do
      body = ~s({"model":"m","messages":[{"role":"user","content":"hi  there"}]})

      assert %Result{arm: :shape, outcome: :no_spans, body: ^body, blocks: [], candidates: 0} =
               shape(body)
    end

    test "a body with tool_results is :unchanged, counting every span as a candidate" do
      body = body([@squeezable, @array])

      assert %Result{arm: :shape, outcome: :unchanged, body: ^body, blocks: [], candidates: 2} =
               shape(body)

      assert_received {[:ixway, :shape, :applied], %{blocks: 0, candidates: 2},
                       %{outcome: :unchanged}}
    end
  end

  describe "the shape arm with the squeeze family" do
    setup do
      configure(families: [Ixway.ShapeTestFamily])
      :ok
    end

    test "a string-form tool_result with double spaces is shaped at exactly its address" do
      body = body([@squeezable, @array])
      {:ok, [string_span, array_span]} = Splicer.scan(body)

      assert %Result{arm: :shape, outcome: :shaped, candidates: 2, blocks: [block]} =
               result = shape(body)

      assert block == %{
               message_index: 2,
               block_index: 0,
               kind: :string,
               family: :test_squeeze,
               bytes_before: byte_size(~s("a  b    c")),
               bytes_after: byte_size(~s("a b c")),
               # A lossless block names no markers.
               markers: []
             }

      assert block.bytes_before > block.bytes_after

      # The decoded output differs from the decoded input at that one
      # address and nowhere else — the system string, the text block, and
      # the array-form tool_result keep their double spaces.
      decoded = Jason.decode!(body)
      shaped = Jason.decode!(result.body)

      assert content_at(shaped, string_span) == %{
               "type" => "tool_result",
               "tool_use_id" => "t",
               "content" => "a b c"
             }

      assert content_at(shaped, array_span) == content_at(decoded, array_span)
      assert shaped["system"] == "be  terse"

      assert put_in(
               decoded,
               ["messages", Access.at(2), "content", Access.at(0), "content"],
               "a b c"
             ) ==
               shaped

      # Every byte outside the span is the client's: same spans, same
      # inter-span segments, and the replacement is the encoded squeeze.
      assert {:ok, [out_string, out_array]} = Splicer.scan(result.body)

      assert outside(result.body, [out_string, out_array]) ==
               outside(body, [string_span, array_span])

      assert Splicer.slice(result.body, out_string) == ~s("a b c")
      assert Splicer.slice(result.body, out_array) == Splicer.slice(body, array_span)
      assert byte_size(result.body) == byte_size(body) - 4
    end

    test "array-form content is untouched even when its text has double spaces" do
      body = body([@array])

      assert %Result{outcome: :unchanged, body: ^body, blocks: [], candidates: 1} = shape(body)
    end

    test "changed?/1 and to_envelope/1 carry the forwarded body only when bytes changed" do
      shaped = shape(body([@squeezable]))
      unchanged = shape(body([@array]))

      assert Result.changed?(shaped)
      refute Result.changed?(unchanged)

      envelope = Result.to_envelope(shaped)
      assert envelope.arm == :shape
      assert envelope.outcome == :shaped
      assert envelope.forwarded_body == shaped.body
      assert envelope.blocks == shaped.blocks
      assert envelope.candidates == 1
      assert is_integer(envelope.elapsed_us) and envelope.elapsed_us >= 0

      assert %{outcome: :unchanged, forwarded_body: nil, blocks: []} =
               Result.to_envelope(unchanged)
    end

    test "[:ixway, :shape, :applied] reports the shaped blocks and their byte totals" do
      shape(body([@squeezable, @array]))

      assert_received {[:ixway, :shape, :applied], measurements, %{outcome: :shaped}}

      assert %{blocks: 1, candidates: 2, bytes_before: 11, bytes_after: 7, elapsed_us: us} =
               measurements

      assert is_integer(us) and us >= 0
    end

    test "a cold and a warm pass over the same body forward identical bytes" do
      body = body([@squeezable, @array])

      Cache.clear()
      cold = shape(body)
      # One verdict per candidate is now memoized, shaped and unchanged alike.
      assert Cache.size() == 2

      warm = shape(body)
      assert Cache.size() == 2

      assert cold.outcome == :shaped
      assert warm.outcome == :shaped
      assert warm.body == cold.body
      assert warm.blocks == cold.blocks
    end
  end

  describe "the inflation guard" do
    test "a family whose output is longer is never applied" do
      configure(families: [InflatingFamily])
      body = body([@squeezable])

      assert %Result{outcome: :unchanged, body: ^body, blocks: [], candidates: 1} = shape(body)
    end

    test "a family whose output is the same length is not applied either — strictly smaller only" do
      configure(families: [SameSizeFamily])
      body = body([{:string, "same  size"}])

      assert %Result{outcome: :unchanged, body: ^body, blocks: [], candidates: 1} = shape(body)
    end

    test "a later family that does shrink the block still wins after a guarded one" do
      configure(families: [InflatingFamily, Ixway.ShapeTestFamily])

      assert %Result{outcome: :shaped, blocks: [%{family: :test_squeeze}]} =
               shape(body([@squeezable]))
    end
  end

  describe "determinism across turns of a recorded session" do
    setup do
      # Generous on purpose: this test is about bytes, not the deadline, and
      # a slow CI box must not read as non-determinism.
      configure(families: [Ixway.ShapeTestFamily], deadline_ms: :timer.seconds(2))
      :ok
    end

    defp turns do
      raw = Map.new(SessionFixture.raw_requests(@fixture))
      for seq <- @fixture_turns, do: {seq, Map.fetch!(raw, seq)}
    end

    # `%{original_span_bytes => replacement_bytes}` for one shaped turn.
    # Addresses are preserved by construction, so the n-th span of the output
    # is the n-th span of the input.
    defp verdicts(raw, shaped) do
      {:ok, spans} = Splicer.scan(raw)
      {:ok, out_spans} = Splicer.scan(shaped)
      assert length(out_spans) == length(spans)

      Enum.zip(spans, out_spans)
      |> Enum.reduce(%{}, fn {span, out_span}, acc ->
        original = Splicer.slice(raw, span)
        replacement = Splicer.slice(shaped, out_span)

        case acc do
          %{^original => seen} ->
            assert seen == replacement,
                   "two blocks with the same bytes shaped differently within one turn"

            acc

          _unseen ->
            Map.put(acc, original, replacement)
        end
      end)
    end

    test "a block shaped on turn N forwards byte-identically on turn N+k, with the memo cleared between" do
      per_turn =
        for {seq, raw} <- turns() do
          Cache.clear()
          result = shape(raw)
          assert result.outcome in [:shaped, :unchanged], "turn #{seq}: #{result.outcome}"
          {seq, result, verdicts(raw, result.body)}
        end

      assert Enum.any?(per_turn, fn {_seq, result, _verdicts} -> result.outcome == :shaped end),
             "no turn shaped anything — the fixture no longer exercises the family"

      # Every original that appears in more than one turn maps to one
      # replacement everywhere it appears.
      {shared, conflicts} =
        per_turn
        |> Enum.flat_map(fn {seq, _result, verdicts} -> Enum.map(verdicts, &{seq, &1}) end)
        |> Enum.group_by(fn {_seq, {original, _replacement}} -> original end)
        |> Enum.filter(fn {_original, seen} -> length(seen) > 1 end)
        |> Enum.reduce({[], []}, fn {original, seen}, {shared, conflicts} ->
          replacements = seen |> Enum.map(fn {_seq, {_o, r}} -> r end) |> Enum.uniq()
          turns_seen = Enum.map(seen, fn {seq, _} -> seq end)

          case replacements do
            [one] -> {[{original, one} | shared], conflicts}
            _many -> {shared, [{turns_seen, replacements} | conflicts]}
          end
        end)

      assert conflicts == [], "a re-sent block shaped differently across turns"
      assert shared != [], "no block was re-sent across turns — nothing was compared"

      # And not vacuously: at least one re-sent block was actually rewritten.
      assert Enum.any?(shared, fn {original, replacement} -> replacement != original end),
             "every re-sent block was left as-is, so identity proved nothing"
    end

    test "every turn's bytes outside its spans are the client's" do
      for {seq, raw} <- turns() do
        Cache.clear()
        result = shape(raw)
        {:ok, spans} = Splicer.scan(raw)
        {:ok, out_spans} = Splicer.scan(result.body)

        assert outside(result.body, out_spans) == outside(raw, spans), "turn #{seq}"
      end
    end
  end

  describe "fail-open" do
    test "a family that outlives the deadline is killed: :timeout, original bytes, a failure on the breaker" do
      configure(families: [StallFamily], deadline_ms: 5)
      body = body([@squeezable])

      assert %Result{arm: :shape, outcome: :timeout, body: ^body, blocks: [], elapsed_us: us} =
               shape(body)

      assert us >= 5_000
      assert us < 1_000_000
      assert_received {[:ixway, :shape, :timeout], %{count: 1}, %{deadline_ms: 5}}
      refute_received {[:ixway, :shape, :applied], _measurements, _metadata}
      assert Breaker.failures() == 1
    end

    # This test was watched failing first: `run/3` used `Task.async`, which
    # links the worker to the request process, and a raising family took the
    # caller down before `Task.yield` could return. The exception is now
    # caught inside the task (`Ixway.Shape.guarded/2`) and handed back as a
    # value.
    test "a family that raises is :failed with the original bytes, and the request survives" do
      configure(families: [RaisingFamily])
      body = body([@squeezable])

      assert %Result{arm: :shape, outcome: :failed, body: ^body, blocks: []} = shape(body)

      assert_received {[:ixway, :shape, :failed], %{count: 1}, %{reason: _reason}}
      assert Breaker.failures() == 1
    end

    test "a body the scanner rejects is :scan_error with the original bytes, and counts as no failure" do
      configure(families: [Ixway.ShapeTestFamily])

      assert %Result{arm: :shape, outcome: :scan_error, body: "[]", blocks: [], candidates: 0} =
               shape("[]")

      assert Breaker.failures() == 0
    end
  end

  describe "the breaker" do
    setup do
      Process.register(self(), ProbeFamily.probe_name())
      :ok
    end

    test "after threshold consecutive failures the arm short-circuits without consulting a family" do
      configure(families: [StallFamily], deadline_ms: 5, breaker_threshold: 2)
      body = body([@squeezable])

      assert %Result{outcome: :timeout} = shape(body)
      assert %Result{outcome: :timeout} = shape(body)
      assert_received {[:ixway, :shape, :breaker_opened], %{count: 1}, %{}}
      assert Breaker.open?()

      # The family list may be perfectly healthy now; the latch still holds.
      configure(families: [ProbeFamily], deadline_ms: 5, breaker_threshold: 2)

      assert %Result{arm: :shape, outcome: :breaker_open, body: ^body, blocks: [], candidates: 0} =
               shape(body)

      assert_received {[:ixway, :shape, :breaker_open], %{count: 1}, %{}}
      refute_received {:family_consulted, _kind}
      refute_received {[:ixway, :shape, :applied], _measurements, _metadata}
    end

    test "reset/0 closes the latch and the next request shapes again" do
      configure(families: [ProbeFamily], breaker_threshold: 2)
      body = body([@squeezable])

      Breaker.record_failure()
      Breaker.record_failure()
      assert %Result{outcome: :breaker_open} = shape(body)
      refute_received {:family_consulted, _kind}

      Breaker.reset()

      assert %Result{outcome: :shaped, blocks: [%{family: :probe}]} = shape(body)
      assert_received {:family_consulted, :string}
    end

    test "record_success/0 closes the latch too" do
      configure(families: [ProbeFamily], breaker_threshold: 2)
      body = body([@squeezable])

      Breaker.record_failure()
      Breaker.record_failure()
      assert %Result{outcome: :breaker_open} = shape(body)

      Breaker.record_success()

      assert %Result{outcome: :shaped} = shape(body)
      assert_received {:family_consulted, :string}
      assert Breaker.failures() == 0
    end
  end
end
