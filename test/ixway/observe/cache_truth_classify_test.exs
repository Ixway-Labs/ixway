defmodule Ixway.Observe.CacheTruthClassifyTest do
  @moduledoc """
  The pure half of cache truth's first claim: every request lands in exactly
  one cache-miss class, and the class is read off the provider's own usage
  against the predecessor's — not off the prefix graph, because 5,287 roots
  in a real-traffic corpus read from cache and 613 chained requests never touch
  it.
  """

  use ExUnit.Case, async: true

  alias Ixway.Observe.CacheTruth

  @now ~U[2026-08-20 12:00:00Z]

  defp usage(read, write_5m, write_1h \\ 0, input \\ 100) do
    %{
      "input_tokens" => input,
      "output_tokens" => 10,
      "cache_read_tokens" => read,
      "cache_write_5m_tokens" => write_5m,
      "cache_write_1h_tokens" => write_1h
    }
  end

  defp facts(overrides) do
    Map.merge(
      %{usage: usage(0, 0), breakpoints: 1, predecessor: nil, requested_at: @now},
      Map.new(overrides)
    )
  end

  # Requested `:ago` seconds before `@now`; completed `:took` seconds later.
  defp predecessor(read, write_5m, opts \\ []) do
    requested_at = DateTime.add(@now, -Keyword.get(opts, :ago, 30), :second)

    %{
      kind: Keyword.get(opts, :kind, :prefix),
      usage: usage(read, write_5m, Keyword.get(opts, :write_1h, 0)),
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, Keyword.get(opts, :took, 5), :second),
      break: Keyword.get(opts, :break)
    }
  end

  describe "the partition" do
    test "every class the classifier can emit is on the documented list" do
      assert Enum.sort(CacheTruth.classes()) ==
               Enum.sort(~w(hit cold_start ttl_expiry prefix_change uncached unknown))
    end

    test "no usage is unknown, with a reason, never a guessed class" do
      assert {"unknown", %{"reason" => "no_usage"}} = CacheTruth.classify(facts(usage: nil))

      assert {"unknown", %{"reason" => "no_usage"}} =
               CacheTruth.classify(facts(usage: %{"output_tokens" => 3}))
    end
  end

  describe "uncached" do
    test "no reads, no writes, no breakpoints: the client never asked" do
      assert {"uncached", %{"reason" => "no_breakpoints"}} =
               CacheTruth.classify(facts(usage: usage(0, 0), breakpoints: 0))
    end

    test "breakpoints present but the provider neither read nor wrote" do
      assert {"uncached", %{"reason" => "not_cached_by_provider", "breakpoints" => 2}} =
               CacheTruth.classify(facts(usage: usage(0, 0), breakpoints: 2))
    end
  end

  describe "provider cache reporting" do
    test "missing cache fields are unknown even when input usage is present" do
      assert {"unknown", %{"reason" => "cache_usage_not_reported"}} =
               CacheTruth.classify(facts(usage: %{"input_tokens" => 200}, breakpoints: 0))
    end

    test "an OpenAI or Codex cache read proves a hit without explicit writes" do
      usage = %{
        "input_tokens" => 2_000,
        "cache_read_tokens" => 1_500,
        "cache_write_5m_tokens" => nil,
        "input_includes_cached" => true
      }

      assert {"hit", %{"read" => 1_500}} = CacheTruth.classify(facts(usage: usage))
    end

    test "an implicit write does not claim a cold start or TTL diagnosis" do
      usage = %{
        "input_tokens" => 2_000,
        "cache_read_tokens" => 0,
        "cache_write_tokens" => 1_500,
        "input_includes_cached" => true
      }

      assert {"unknown", %{"reason" => "implicit_cache_outcome_unknown"}} =
               CacheTruth.classify(facts(usage: usage))
    end

    test "partial exclusive usage cannot infer a cache miss" do
      usage = %{"input_tokens" => 200, "cache_read_tokens" => 0}

      assert {"unknown", %{"reason" => "partial_cache_usage"}} =
               CacheTruth.classify(facts(usage: usage))
    end

    test "translated usage never infers an Anthropic TTL expiry from its intermediate shape" do
      usage = usage(100, 0)
      pred = predecessor(900, 100, ago: 500)

      assert {"hit", %{"reason" => "reported_cache_read"}} =
               CacheTruth.classify(facts(usage: usage, predecessor: pred, egress_path: "req_llm"))
    end

    test "translated zero cache fields do not prove the provider cached nothing" do
      assert {"unknown", %{"reason" => "translated_zero_cache_usage_unverified"}} =
               CacheTruth.classify(facts(usage: usage(0, 0), egress_path: "req_llm"))
    end
  end

  describe "without a predecessor" do
    test "a root that reads from cache is a hit, not a cold start" do
      assert {"hit", detail} = CacheTruth.classify(facts(usage: usage(5_000, 200)))
      assert detail["predecessor"] == nil
      assert detail["read"] == 5_000
    end

    test "a root that only writes is a cold start" do
      assert {"cold_start", %{"write" => 1_200}} =
               CacheTruth.classify(facts(usage: usage(0, 1_200)))
    end
  end

  describe "against a predecessor" do
    test "reading exactly the predecessor's read + write is a hit" do
      pred = predecessor(9_000, 1_000)

      assert {"hit", %{"expected_read" => 10_000, "read" => 10_000}} =
               CacheTruth.classify(facts(usage: usage(10_000, 300), predecessor: pred))
    end

    test "reading more than expected is still a hit" do
      pred = predecessor(9_000, 1_000)
      assert {"hit", _} = CacheTruth.classify(facts(usage: usage(10_400, 0), predecessor: pred))
    end

    test "a predecessor that never cached makes this request's first write a cold start" do
      pred = predecessor(0, 0)

      assert {"cold_start", _} =
               CacheTruth.classify(facts(usage: usage(0, 800), predecessor: pred))
    end

    test "falling short inside the TTL is a prefix change, with the shortfall" do
      pred = predecessor(9_000, 1_000, ago: 60)

      assert {"prefix_change", detail} =
               CacheTruth.classify(facts(usage: usage(4_000, 6_300), predecessor: pred))

      assert detail["shortfall"] == 6_000
      assert detail["gap_seconds"] == 60
      assert detail["gap_from"] == "predecessor_requested_at"
      assert detail["ttl_seconds"] == 300
      assert detail["ttl_basis"] == "write_5m"
    end

    test "falling short after the 5m TTL is an expiry" do
      pred = predecessor(9_000, 1_000, ago: 301)

      assert {"ttl_expiry", %{"ttl_seconds" => 300}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end

    # Anthropic measures the lifetime from the start of the request that read
    # or wrote the entry; streaming time counts against it. A 4-minute
    # response followed by a turn 2 minutes after it finished is 6 minutes
    # past the refresh: the 5m entry is gone.
    test "a long response does not restart the TTL: the gap runs from its request" do
      pred = predecessor(9_000, 1_000, ago: 360, took: 240)

      assert {"ttl_expiry", detail} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))

      assert detail["gap_seconds"] == 360
      assert detail["ttl_seconds"] == 300
    end

    test "a long response with a quick follow-up inside the TTL is still a prefix change" do
      # Requested 4m ago, ran 3m40s: the follow-up is inside 5m of the request.
      pred = predecessor(9_000, 1_000, ago: 240, took: 220)

      assert {"prefix_change", %{"gap_seconds" => 240}} =
               CacheTruth.classify(facts(usage: usage(2_000, 8_300), predecessor: pred))
    end

    test "a predecessor that wrote at the 1h tier is judged against 3600 seconds" do
      pred = predecessor(9_000, 0, write_1h: 1_000, ago: 900)

      assert {"prefix_change", %{"ttl_seconds" => 3_600, "ttl_basis" => "write_1h"}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end

    test "past an hour, a 1h write has expired too" do
      pred = predecessor(9_000, 0, write_1h: 1_000, ago: 3_601, took: 600)

      assert {"ttl_expiry", %{"ttl_seconds" => 3_600}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end

    test "the same gap is an expiry after a 5m write and a prefix change after a 1h write" do
      five = predecessor(9_000, 1_000, ago: 900)
      hour = predecessor(9_000, 0, write_1h: 1_000, ago: 900)

      assert {"ttl_expiry", _} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: five))

      assert {"prefix_change", _} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: hour))
    end

    test "a 5m write after a 1h write expires on the 5m clock" do
      # 1h entries precede 5m ones, so the 5m tail is the first to go.
      pred = predecessor(8_000, 1_000, write_1h: 1_000, ago: 900)

      assert {"ttl_expiry", %{"ttl_seconds" => 300, "ttl_basis" => "write_5m"}} =
               CacheTruth.classify(facts(usage: usage(9_000, 1_300), predecessor: pred))
    end

    test "a read-only predecessor's tier is unknown, not assumed to be 5m" do
      # It refreshed an entry whose tier its usage does not state.
      inside = predecessor(10_000, 0, ago: 120)
      between = predecessor(10_000, 0, ago: 900)
      beyond = predecessor(10_000, 0, ago: 3_700)

      assert {"prefix_change", %{"ttl_basis" => "unknown", "ttl_seconds" => nil}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: inside))

      assert {"unknown", %{"reason" => "ttl_tier_unknown", "gap_seconds" => 900}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: between))

      assert {"ttl_expiry", %{"ttl_basis" => "unknown"}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: beyond))
    end

    test "a predecessor without a request time is unknown, not judged from its completion" do
      pred = %{predecessor(9_000, 1_000) | requested_at: nil}

      assert {"unknown", %{"reason" => "predecessor_clock_unknown", "shortfall" => 10_000}} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end

    test "a prefix break names its cause in the detail" do
      pred = predecessor(9_000, 1_000, kind: :agent, break: "tools_change")

      assert {"prefix_change", %{"break" => "tools_change", "predecessor" => "agent"}} =
               CacheTruth.classify(facts(usage: usage(2_000, 8_300), predecessor: pred))
    end

    test "a predecessor with no completion time is measured from its request time" do
      pred = %{
        kind: :prefix,
        usage: usage(9_000, 1_000),
        completed_at: nil,
        requested_at: DateTime.add(@now, -400, :second),
        break: nil
      }

      assert {"ttl_expiry", _} =
               CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end
  end

  describe "frozen_floor/2" do
    defp block(section, message_index, chars, opts \\ []) do
      %{
        section: section,
        message_index: message_index,
        block_type: Keyword.get(opts, :type, "text"),
        char_len: chars,
        image_w: nil,
        image_h: nil,
        cache_control: Keyword.get(opts, :cache_control)
      }
    end

    # Three messages of 3,000 prose chars each (≈1,000 tokens apiece at the
    # calibrated 3.0), behind a 3,000-char system prompt.
    defp thread do
      [
        block("system", nil, 3_000),
        block("messages", 0, 3_000),
        block("messages", 1, 3_000),
        block("messages", 2, 3_000)
      ]
    end

    test "nothing is frozen without a cache read" do
      assert %{message_index: nil, method: "none"} = CacheTruth.frozen_floor(thread(), 0)
      assert %{message_index: nil, method: "none"} = CacheTruth.frozen_floor([], 500)
    end

    test "walks the estimate to the message index the cached tokens reach" do
      # System (1,000) + message 0 (1,000) = 2,000 ≤ 2,100 < 3,000.
      assert %{message_index: 1, method: "estimate"} = CacheTruth.frozen_floor(thread(), 2_100)
    end

    test "a cache read that stops inside the system prompt freezes no messages" do
      assert %{message_index: 0} = CacheTruth.frozen_floor(thread(), 500)
    end

    test "the trailing message is never frozen, however large the read" do
      assert %{message_index: 2} = CacheTruth.frozen_floor(thread(), 1_000_000)
    end

    test "snaps to a breakpoint when the estimate lands near one" do
      blocks = [
        block("system", nil, 3_000),
        block("messages", 0, 3_000, cache_control: %{"type" => "ephemeral"}),
        block("messages", 1, 3_000),
        block("messages", 2, 3_000)
      ]

      # The estimate says 2,000 at the breakpoint; a read of 2,250 is within
      # 15% of it, so the floor is the breakpoint rather than the raw walk.
      assert %{message_index: 1, method: "breakpoint"} = CacheTruth.frozen_floor(blocks, 2_250)
    end
  end

  describe "the requested TTL tier" do
    # The predecessor read 10_000; the request reads 0, so every case is a
    # short read judged on the gap from the predecessor's request start.
    defp judged(ttls, ago, opts \\ []) do
      pred =
        10_000
        |> predecessor(Keyword.get(opts, :write_5m, 0),
          write_1h: Keyword.get(opts, :write_1h, 0),
          ago: ago
        )
        |> Map.put(:requested_ttls, ttls)

      CacheTruth.classify(facts(usage: usage(0, 10_300), predecessor: pred))
    end

    test "requested 5m: the clock is 300s from the predecessor's request start" do
      assert {"prefix_change", %{"ttl_basis" => "requested_5m", "ttl_seconds" => 300} = d} =
               judged(["5m"], 300)

      assert d["ttl_source"] == "requested"
      assert d["ttl_mixed"] == false
      assert {"ttl_expiry", %{"gap_seconds" => 301}} = judged(["5m"], 301)
    end

    test "requested 1h: a read-only predecessor is decisive between 5m and 1h" do
      assert {"prefix_change", %{"ttl_basis" => "requested_1h", "ttl_seconds" => 3_600}} =
               judged(["1h"], 3_600)

      assert {"ttl_expiry", %{"ttl_seconds" => 3_600}} = judged(["1h"], 3_601)
      assert {"prefix_change", %{"ttl_basis" => "requested_1h"}} = judged(["1h"], 900)
    end

    test "mixed 5m+1h judges the 5m tail and records the mixed state" do
      assert {"prefix_change", %{"ttl_seconds" => 300, "ttl_mixed" => true} = d} =
               judged(["1h", "5m"], 300)

      assert d["ttl_basis"] == "requested_mixed"
      assert d["ttl_requested"] == ["5m", "1h"]
      assert {"ttl_expiry", %{"ttl_mixed" => true}} = judged(["5m", "1h"], 301)
    end

    test "requested but not reported: the request wins over silent usage" do
      assert {"ttl_expiry", %{"ttl_basis" => "requested_5m"}} = judged(["5m"], 900)
    end

    test "reported but no cache_control: the reported tier, as before" do
      assert {"ttl_expiry", %{"ttl_basis" => "write_5m", "ttl_source" => "reported"}} =
               judged([], 301, write_5m: 1_000)

      assert {"prefix_change", %{"ttl_basis" => "write_1h", "ttl_source" => "reported"}} =
               judged([], 3_600, write_1h: 1_000)

      assert {"ttl_expiry", %{"ttl_basis" => "write_1h"}} = judged([], 3_601, write_1h: 1_000)
    end

    test "both tiers reported without cache_control records mixed" do
      assert {"ttl_expiry", %{"ttl_basis" => "write_5m", "ttl_mixed" => true}} =
               judged([], 301, write_5m: 500, write_1h: 500)
    end

    test "unloaded or empty requested tiers leave the reported logic untouched" do
      assert {"unknown", %{"reason" => "ttl_tier_unknown", "ttl_source" => "none"}} =
               judged(nil, 900)

      assert {"unknown", %{"reason" => "ttl_tier_unknown"}} = judged([], 900)
    end

    test "a requested tier the usage contradicts abstains between 5m and 1h" do
      assert {"unknown",
              %{
                "reason" => "ttl_tier_unknown",
                "ttl_conflict" => true,
                "ttl_basis" => "requested_reported_conflict",
                "ttl_reported" => ["5m"]
              }} = judged(["1h"], 900, write_5m: 1_000)

      # The decisive ends still classify.
      assert {"prefix_change", %{"ttl_conflict" => true}} = judged(["1h"], 120, write_5m: 1_000)
      assert {"ttl_expiry", %{"ttl_conflict" => true}} = judged(["1h"], 3_700, write_5m: 1_000)
    end

    test "requested_ttls/1 reads breakpoints, defaulting a bare ephemeral to 5m" do
      assert CacheTruth.requested_ttls([nil, %{"type" => "ephemeral"}]) == ["5m"]

      assert CacheTruth.requested_ttls([
               %{"type" => "ephemeral", "ttl" => "1h"},
               %{"type" => "ephemeral"},
               %{"type" => "ephemeral", "ttl" => "1h"}
             ]) == ["5m", "1h"]

      assert CacheTruth.requested_ttls([nil]) == []
    end
  end
end
