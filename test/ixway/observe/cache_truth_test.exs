defmodule Ixway.Observe.CacheTruthTest do
  @moduledoc """
  The derived half of cache truth: the class and the frozen floor are written at
  derivation, every derived row carries one, the report partitions the
  window, and a second derivation reproduces the first byte for byte.
  """

  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Ixway.Observe
  alias Ixway.Observe.Blocks.Sequence
  alias Ixway.Observe.{CacheTruth, Derive, Envelope, RequestRecord}
  alias Mix.Tasks.Ixway.Reingest

  @model "cache-truth-model"

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp settle!(attrs) do
    base = %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      requested_model: @model,
      resolved_model: @model,
      backend_id: "cache-truth-backend",
      session: %{
        id: "cache-truth-#{System.unique_integer([:positive])}",
        agent_id: nil,
        parent: nil,
        source: "client_header"
      },
      egress_path: :passthrough
    }

    Observe.emit(struct!(base, attrs))
  end

  @first ~s({"model":"#{@model}","messages":[{"role":"user","content":[{"type":"text","text":"alpha beta gamma","cache_control":{"type":"ephemeral","ttl":"1h"}}]}]})

  @second ~s({"model":"#{@model}","messages":[{"role":"user","content":[{"type":"text","text":"alpha beta gamma"}]},) <>
            ~s({"role":"assistant","content":"reply"},{"role":"user","content":[{"type":"text","text":"delta","cache_control":{"type":"ephemeral","ttl":"1h"}}]}]})

  # The same first turn with the default (5m) breakpoint, so the requested
  # and reported tiers agree.
  @first_5m String.replace(@first, ~s(,"ttl":"1h"), "")

  # A conversation whose second turn reads exactly what the first wrote.
  defp settle_conversation! do
    settle!(
      request_body: @first,
      usage_override: %{
        "input_tokens" => 100,
        "output_tokens" => 10,
        "cache_write_1h_tokens" => 900
      }
    )

    Observe.sync()
    run_derivation!()

    settle!(
      request_body: @second,
      usage_override: %{
        "input_tokens" => 200,
        "output_tokens" => 50,
        "cache_read_tokens" => 900,
        "cache_write_1h_tokens" => 100
      }
    )

    Observe.sync()
    run_derivation!()
  end

  defp run_derivation! do
    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(
        from r in RequestRecord, where: is_nil(r.derived_at), select: type(r.id, Ecto.UUID)
      )
      |> Enum.each(&Derive.enqueue/1)
    end)
  end

  defp rederive_all! do
    Oban.Testing.with_testing_mode(:inline, fn ->
      Repo.all(from r in RequestRecord, select: type(r.id, Ecto.UUID))
      |> Enum.each(&Derive.enqueue/1)
    end)
  end

  defp rows, do: Repo.all(from r in RequestRecord, order_by: r.requested_at)

  defp window, do: {DateTime.add(DateTime.utc_now(), -3600, :second), DateTime.utc_now()}

  describe "derivation" do
    test "a first write is a cold start and the turn that reads it back is a hit" do
      settle_conversation!()
      [first, second] = rows()

      assert first.cache_miss_class == "cold_start"
      assert first.cache_miss_detail["predecessor"] == nil
      assert first.frozen_floor_message_index == nil

      assert second.cache_miss_class == "hit"
      assert second.cache_miss_detail["predecessor"] == "prefix"
      assert second.cache_miss_detail["expected_read"] == 900
      assert second.cache_miss_detail["read"] == 900
    end

    test "the frozen floor never reaches the trailing message" do
      settle_conversation!()
      [_first, second] = rows()

      # 900 tokens read against a few dozen characters of prompt: the walk
      # runs off the end and the cap holds it at the last message.
      assert second.frozen_floor_message_index == 2
      assert second.cache_miss_detail["frozen_floor_method"] in ["estimate", "breakpoint"]
    end

    test "missing cache usage remains unknown even without breakpoints" do
      settle!(
        request_body: ~s({"model":"#{@model}","messages":[{"role":"user","content":"plain"}]}),
        usage_override: %{"input_tokens" => 40, "output_tokens" => 5}
      )

      Observe.sync()
      run_derivation!()

      [row] = rows()
      assert row.cache_miss_class == "unknown"
      assert row.cache_miss_detail["reason"] == "cache_usage_not_reported"
    end

    test "re-derivation reproduces the same columns" do
      settle_conversation!()

      before =
        Enum.map(
          rows(),
          &{&1.cache_miss_class, &1.cache_miss_detail, &1.frozen_floor_message_index}
        )

      rederive_all!()

      after_rows =
        Enum.map(
          rows(),
          &{&1.cache_miss_class, &1.cache_miss_detail, &1.frozen_floor_message_index}
        )

      assert after_rows == before
    end
  end

  describe "the cache clock over history" do
    # The first turn was requested six minutes ago and streamed for four;
    # the second arrives two minutes after it finished and reads nothing.
    # Anthropic's 5m lifetime ran from the first request's start, so this is
    # an expiry, which the completion clock called a prefix change.
    defp settle_long_response!(
           first \\ @first_5m,
           first_usage \\ %{"cache_write_5m_tokens" => 900}
         ) do
      now = DateTime.utc_now()

      settle!(
        request_body: first,
        requested_at: DateTime.add(now, -360, :second),
        completed_at: DateTime.add(now, -120, :second),
        usage_override: Map.merge(%{"input_tokens" => 100, "output_tokens" => 10}, first_usage)
      )

      Observe.sync()
      run_derivation!()

      settle!(
        request_body: @second,
        requested_at: now,
        completed_at: now,
        usage_override: %{
          "input_tokens" => 200,
          "output_tokens" => 50,
          "cache_read_tokens" => 0,
          "cache_write_5m_tokens" => 1_000
        }
      )

      Observe.sync()
      run_derivation!()
    end

    test "agent history is read only for explicit cache activity that needs a predecessor" do
      request = %{
        id: Ecto.UUID.generate(),
        derived_agent_id: Ecto.UUID.generate(),
        prefix_parent_id: nil,
        prefix_break: nil,
        requested_at: DateTime.utc_now(),
        egress_path: "passthrough"
      }

      for {usage, expected} <- [
            {nil, "unknown"},
            {%{"input_tokens" => 4}, "unknown"},
            {%{"input_tokens" => 4, "cache_write_5m_tokens" => 0}, "uncached"},
            {%{"input_tokens" => 4, "cache_read_tokens" => 2, "input_includes_cached" => true},
             "hit"}
          ] do
        {fields, queries} =
          with_query_sources(fn -> CacheTruth.fields(Map.put(request, :usage, usage), []) end)

        assert fields[:cache_miss_class] == expected
        assert queries == []
      end

      active = Map.put(request, :usage, %{"input_tokens" => 4, "cache_write_5m_tokens" => 2})
      {fields, sources} = with_query_sources(fn -> CacheTruth.fields(active, []) end)
      assert fields[:cache_miss_class] == "cold_start"
      assert sources == ["gateway_requests"]
    end

    test "derivation judges the gap from the predecessor's request" do
      settle_long_response!()
      [_first, second] = rows()

      assert second.cache_miss_class == "ttl_expiry"
      assert second.cache_miss_detail["predecessor"] == "prefix"
      assert second.cache_miss_detail["gap_seconds"] in 359..361
      assert second.cache_miss_detail["ttl_seconds"] == 300
    end

    test "a read-only predecessor's requested 1h TTL is read from its stored blocks" do
      # Six minutes: past 5m, inside 1h. The predecessor's usage names no
      # tier (it only read), so version 9 said unknown; its request asked
      # for 1h, so the second turn's miss is a prefix change.
      settle_long_response!(@first, %{"cache_read_tokens" => 900})
      [_first, second] = rows()

      assert second.cache_miss_class == "prefix_change"
      assert second.cache_miss_detail["ttl_basis"] == "requested_1h"
      assert second.cache_miss_detail["ttl_source"] == "requested"
      assert second.cache_miss_detail["ttl_mixed"] == false
      assert second.cache_miss_detail["ttl_seconds"] == 3_600
    end

    test "cache shortfalls use stored breakpoints and preserve the legacy answer" do
      settle_long_response!(@first, %{"cache_read_tokens" => 900})
      [first, second] = rows()
      request = Map.put(second, :parent, first)
      blocks = Sequence.input_blocks(second.id)

      {modern, sources} = with_query_sources(fn -> CacheTruth.fields(request, blocks) end)
      assert sources == ["block_sequences"]
      assert modern[:cache_miss_detail]["ttl_basis"] == "requested_1h"

      # Before sequences stored breakpoints, the single-member sequence's
      # controls lived on the request's own physical input rows.
      assert {1, nil} =
               Repo.update_all(
                 from(s in "block_sequences",
                   where: s.gateway_request_id == type(^first.id, :binary_id)
                 ),
                 set: [breakpoints: nil]
               )

      assert {1, nil} =
               Repo.update_all(
                 from(b in "request_blocks",
                   where:
                     b.gateway_request_id == type(^first.id, :binary_id) and
                       b.direction == "input"
                 ),
                 set: [cache_control: %{"type" => "ephemeral", "ttl" => "1h"}]
               )

      {legacy, sources} = with_query_sources(fn -> CacheTruth.fields(request, blocks) end)
      assert sources == ["block_sequences", "request_input_blocks"]
      assert legacy == modern
    end

    test "a requested tier the predecessor's usage contradicts abstains" do
      settle_long_response!(@first, %{"cache_write_5m_tokens" => 900})
      [_first, second] = rows()

      assert second.cache_miss_class == "unknown"
      assert second.cache_miss_detail["reason"] == "ttl_tier_unknown"
      assert second.cache_miss_detail["ttl_conflict"] == true
    end

    test "reingest --stale reclassifies a row derived under the completion clock" do
      settle_long_response!()
      [_first, second] = rows()
      id = Ecto.UUID.dump!(second.id)

      # What version 8 wrote: the gap from completion, inside the TTL.
      Repo.update_all(
        from(r in "gateway_requests", where: r.id == ^id),
        set: [
          cache_miss_class: "prefix_change",
          cache_miss_detail: %{"gap_seconds" => 120, "ttl_seconds" => 300},
          derive_version: Derive.derive_version() - 1
        ]
      )

      assert capture_io(fn -> Reingest.run(["--stale", "--dry-run"]) end) =~
               "1 request(s) would be enqueued"

      Oban.Testing.with_testing_mode(:inline, fn ->
        capture_io(fn -> Reingest.run(["--stale"]) end)
      end)

      reclassified = Repo.get!(RequestRecord, second.id)
      assert reclassified.cache_miss_class == "ttl_expiry"
      assert reclassified.cache_miss_detail["gap_from"] == "predecessor_requested_at"

      assert Repo.one(from r in "gateway_requests", where: r.id == ^id, select: r.derive_version) ==
               Derive.derive_version()

      # Idempotent: nothing is stale any more, and a second pass changes nothing.
      assert capture_io(fn -> Reingest.run(["--stale", "--dry-run"]) end) =~
               "0 request(s) would be enqueued"
    end
  end

  describe "report and audit" do
    test "the report's cells sum to the derived rows, one class each" do
      settle_conversation!()
      {from, to} = window()

      cells = CacheTruth.report(from, to)
      assert Enum.sum(Enum.map(cells, & &1.requests)) == 2
      assert Enum.sort(Enum.map(cells, & &1.class)) == ["cold_start", "hit"]
      assert Enum.find(cells, &(&1.class == "cold_start")).write_tokens == 900
    end

    test "the audit finds nothing to say about a derived corpus" do
      settle_conversation!()
      assert CacheTruth.partition_findings() == []
    end

    test "the audit names a derived row that lost its class" do
      settle_conversation!()

      Repo.update_all(from(r in RequestRecord), set: [cache_miss_class: nil])

      assert ["2 derived request(s) carry no cache-miss class"] =
               CacheTruth.partition_findings()
    end
  end

  defp with_query_sources(fun) do
    owner = self()
    tag = make_ref()

    :ok =
      :telemetry.attach(
        tag,
        [:ixway, :repo, :query],
        fn _, _, metadata, _ ->
          if self() == owner, do: send(owner, {tag, metadata.source})
        end,
        nil
      )

    try do
      {fun.(), query_sources(tag, [])}
    after
      :telemetry.detach(tag)
    end
  end

  defp query_sources(tag, sources) do
    receive do
      {^tag, source} -> query_sources(tag, [source | sources])
    after
      0 -> Enum.reverse(sources)
    end
  end
end
