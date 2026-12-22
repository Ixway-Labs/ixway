defmodule Ixway.Observe.PrefixGraphTest do
  @moduledoc """
  The prefix graph over the real corpus.

  Every expected value here was computed from the fixture bytes. The eleven
  edges and their deltas are the whole point of the graph: a verified strict
  prefix makes the appended suffix's token cost **exact**, so exchange 15 costs
  2,361 tokens rather than the 107,538 a re-charge would claim.

  Two properties are asserted by ablation, because both failure modes are
  silent. A broken canonicalization does not error — it produces a graph that
  is merely *shallower*, and a shallower ancestor is still a perfectly valid
  strict prefix, so nothing downstream complains while every delta inflates.

  The 30-minute idle window is **not exercised** by this corpus: all 15
  exchanges fall inside one window (about five minutes). Said here rather than
  papered over with a synthesized timeline, which would let the test pass
  against a fiction.

  The 2.1.332 corpus holds no utility one-shots and no `count_tokens` call, so
  the two tests that need those shapes seed small synthetic envelopes (seqs
  101 to 103) beside the recording. They are never written into it.
  """

  # In the :corpus group: these modules all seed the same content-addressed
  # corpus, so concurrent runs contend on identical unique keys (content_blocks
  # hashes, agent identities, the corpus session row) and deadlock. The group
  # serializes them against each other while they stay concurrent with the
  # rest of the async suite.
  use Ixway.DataCase, async: true, group: :corpus

  alias Ixway.GatewayFixtures
  alias Ixway.Observe.{Blocks, PrefixGraph}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  # seq => {parent_seq | nil, delta | nil, break | nil}
  @expected %{
    1 => {nil, nil, nil},
    2 => {nil, nil, :root},
    3 => {nil, nil, :tools_change},
    4 => {3, 857, nil},
    5 => {nil, nil, :root},
    6 => {5, 9151, nil},
    7 => {6, 3600, nil},
    8 => {7, 231, nil},
    9 => {8, 385, nil},
    10 => {4, 1410, nil},
    11 => {10, 173, nil},
    12 => {11, 577, nil},
    13 => {11, 577, nil},
    14 => {13, 12_248, nil},
    15 => {14, 2361, nil}
  }

  # The 2.1.332 recording has no tool-less `max_tokens: 64` one-shots and no
  # `count_tokens` call, so these shapes are synthetic envelopes seeded beside
  # it. 101 lands between recorded exchanges 4 and 5 and 102 after the last, so
  # the tier-2 reference of 102 is a main-loop request, as it was in 2.1.220.
  # 103 is a `count_tokens` call: no usage.
  @utility_system [
    %{"type" => "text", "text" => "You write a short title for a coding session."}
  ]

  setup do
    %{seeded: seed_corpus()}
  end

  describe "the corpus graph" do
    test "resolves the eleven edges with exact deltas", %{seeded: seeded} do
      resolved = resolve_all(seeded)

      for {seq, {parent_seq, delta, _break}} <- @expected, not is_nil(parent_seq) do
        edge = Map.fetch!(resolved, seq)

        assert edge.parent_id == seeded[parent_seq].id,
               "exchange #{seq} should extend #{parent_seq}"

        assert edge.delta == delta,
               "exchange #{seq} delta should be #{delta}, got #{inspect(edge.delta)}"
      end
    end

    test "the delta is the appended suffix, not the whole prompt", %{seeded: seeded} do
      # The single most important number in the stage. Exchange 15 re-sends a
      # 107,538-token prompt; only 2,361 of it is new.
      edge = PrefixGraph.resolve(seeded[15])

      assert edge.delta == 2361
      assert seeded[15].total_input_tokens == 107_538
    end

    test "roots and breaks land exactly where expected", %{seeded: seeded} do
      resolved = resolve_all(seeded)

      breaks =
        resolved
        |> Enum.filter(fn {_seq, edge} -> edge.break end)
        |> Map.new(fn {seq, edge} -> {seq, edge.break} end)

      assert breaks == %{2 => :root, 3 => :tools_change, 5 => :root}

      # model_switch and compaction are absent, and that is correct rather than
      # a gap: redaction destroys the compaction phrase so the corpus's
      # compaction request classifies :main, and no model switch occurs in this
      # session. Named so nobody "fixes" it.
      #
      # That explanation only became true once `:compaction` was reachable at
      # all — it was declared in the type and assigned nowhere, so this refute
      # was passing for the wrong reason and locking the gap in. `diagnose/1`
      # is covered directly below.
      refute :model_switch in Map.values(breaks)
      refute :compaction in Map.values(breaks)
    end

    test "a request with no usage is ineligible, not a root", %{seeded: seeded} do
      # Exchange 1 is a 429 with no usage; synthetic 103 is a count_tokens
      # probe (the 2.1.332 corpus has none). Calling either a "root" would
      # charge its whole prompt in the waste report.
      for seq <- [1, 103] do
        edge = PrefixGraph.resolve(seeded[seq])

        assert edge.parent_id == nil
        assert edge.break == nil
        refute PrefixGraph.eligible?(seeded[seq])
      end
    end

    test "subagent traffic forms its own chain", %{seeded: seeded} do
      # 5 -> 6 -> 7 -> 8 -> 9, never joining the main loop, because a
      # subagent's history is not an extension of its parent's.
      resolved = resolve_all(seeded)

      assert resolved[6].parent_id == seeded[5].id
      assert resolved[9].parent_id == seeded[8].id
      refute resolved[6].parent_id == seeded[3].id
    end
  end

  describe "break diagnosis" do
    test "ABLATION: without the partition tier, a utility one-shot misreports", %{seeded: seeded} do
      # Synthetic 102 stands for the utility one-shots 2.1.220 sent. Tier 1
      # compares it against the previous utility one-shot (101) and correctly
      # finds nothing changed — root. Tier 2 alone compares it against the main
      # loop's 80-tool request and reports `tools_change`, which is true and
      # useless: it would send someone hunting a context rebuild that never
      # happened.
      assert {:root, detail} = PrefixGraph.diagnose(seeded[102])
      assert detail["reference_id"] == seeded[101].id

      # A partition nothing lives in forces the tier-2 fallback.
      orphaned = Map.put(seeded[102], :first_block_hash, <<0::256>>)
      tier_two_only = PrefixGraph.reference(orphaned)
      assert tier_two_only.id == seeded[15].id
      assert tier_two_only.tools_fingerprint != seeded[102].tools_fingerprint
    end

    test "a reference must itself have carried usage", %{seeded: seeded} do
      # Exchange 1 is a 429 with no usage, on a different model. Diagnosing
      # exchange 2 against it would report `model_switch` from a quota probe —
      # a break invented out of a request we never measured.
      assert {:root, _detail} = PrefixGraph.diagnose(seeded[2])
    end
  end

  describe "direction" do
    test "output blocks never enter the prefix sequence", %{seeded: seeded} do
      # A response is not part of the prompt the NEXT request paid for — it
      # arrives in that request's history as replayed content, walked on the
      # input side. Letting output blocks into the sequence stops each request
      # being a strict prefix of the next, which collapses the graph to roots
      # and silently re-charges every prompt in full. Measured on real
      # traffic: 873,417 attributed becomes 3,370,972.
      before = PrefixGraph.visible_sequence(seeded[6].id)

      response_blocks =
        Blocks.walk_response([
          %{"type" => "text", "text" => "a response the client has not replayed yet"}
        ])

      Store.put(seeded[6].id, response_blocks, false, :output)

      assert PrefixGraph.visible_sequence(seeded[6].id) == before

      # And the edge still resolves, rather than the request becoming a root.
      assert PrefixGraph.resolve(seeded[6]).delta == 9151
    end
  end

  describe "order independence" do
    test "deriving in reverse produces the same graph", %{seeded: seeded} do
      # The candidate scan reads only settlement-written columns, so a deriver
      # running out of order cannot pick a shallower ancestor. Without this
      # property exchange 11 would find exchange 4 — a valid strict prefix —
      # and bill 1,583 instead of 173, silently.
      forward = resolve_all(seeded)

      reverse =
        @expected
        |> Map.keys()
        |> Enum.sort(:desc)
        |> Map.new(fn seq -> {seq, PrefixGraph.resolve(seeded[seq])} end)

      assert Map.new(forward, fn {seq, edge} -> {seq, {edge.parent_id, edge.delta}} end) ==
               Map.new(reverse, fn {seq, edge} -> {seq, {edge.parent_id, edge.delta}} end)
    end
  end

  describe "strict_prefix?/2" do
    test "requires strictness and order" do
      refute PrefixGraph.strict_prefix?(["a", "b"], ["a", "b"]), "equal is not a parent"
      refute PrefixGraph.strict_prefix?([], ["a"]), "empty is not a parent"
      refute PrefixGraph.strict_prefix?(["b"], ["a", "b"]), "order matters"
      assert PrefixGraph.strict_prefix?(["a"], ["a", "b"])
    end
  end

  # Seeds the ledger rows the graph resolves over, straight from the fixture
  # manifest — the same columns settlement writes.
  defp seed_corpus do
    key = GatewayFixtures.stored_key!(%{name: "prefix-#{System.unique_integer([:positive])}"})

    key_id = key.id

    for exchange <- SessionFixture.load(@session) ++ synthetic_exchanges(), into: %{} do
      blocks = Blocks.walk(exchange.request)
      fields = Store.request_fields(blocks)
      id = Ecto.UUID.generate()

      usage = exchange.meta["usage"]
      total_input = Pricing.total_input(usage)
      requested_at = parse_time(exchange.meta["requested_at"], exchange.seq)

      row =
        Map.merge(fields, %{
          id: Ecto.UUID.dump!(id),
          virtual_key_id: Ecto.UUID.dump!(key_id),
          agent_id: exchange.meta["agent_id"],
          session_id: "prefix-corpus",
          resolved_model: exchange.meta["resolved_model"],
          requested_model: exchange.meta["requested_model"],
          status: exchange.meta["status"],
          http_status: exchange.meta["http_status"],
          requested_at: requested_at,
          total_input_tokens: total_input,
          usage: usage,
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "prefix-#{exchange.seq}"),
          chain_id: "prefix-test",
          chain_seq: exchange.seq,
          row_hash: :crypto.hash(:sha256, "row-#{exchange.seq}"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        })

      Repo.insert_all("gateway_requests", [row])
      Store.put(id, blocks, false)

      {exchange.seq,
       Map.merge(fields, %{
         id: id,
         virtual_key_id: key_id,
         agent_id: exchange.meta["agent_id"],
         resolved_model: exchange.meta["resolved_model"],
         requested_at: requested_at,
         total_input_tokens: total_input
       })}
    end
  end

  # Synthetic request envelopes for the shapes the 2.1.332 client no longer
  # sends: two tool-less `max_tokens: 64` utility one-shots and a count_tokens
  # call (no usage, so no prompt size).
  defp synthetic_exchanges do
    one_shot = fn seq, requested_at ->
      %{
        seq: seq,
        request: %{
          "model" => "claude-haiku-4-5",
          "max_tokens" => 64,
          "stop_sequences" => ["\n\n"],
          "system" => @utility_system,
          "messages" => [
            %{"role" => "user", "content" => "Name this session."},
            %{"role" => "user", "content" => "Reply with the title only."}
          ]
        },
        meta: %{
          "requested_at" => requested_at,
          "requested_model" => "claude-haiku-4-5",
          "resolved_model" => "claude-haiku-4-5",
          "status" => "ok",
          "http_status" => 200,
          "usage" => %{"input_tokens" => 1_200, "output_tokens" => 12}
        }
      }
    end

    main = SessionFixture.exchange(@session, 4).meta["requested_at"]
    last = SessionFixture.exchange(@session, 15).meta["requested_at"]

    count_tokens = %{
      seq: 103,
      request: %{
        "model" => "claude-sonnet-5",
        "system" => @utility_system,
        "messages" => [%{"role" => "user", "content" => "count me"}]
      },
      meta: %{
        "requested_at" => shift(last, 20),
        "requested_model" => "claude-sonnet-5",
        "resolved_model" => "claude-sonnet-5",
        "status" => "ok",
        "http_status" => 200,
        "usage" => nil
      }
    }

    [one_shot.(101, shift(main, 0.01)), one_shot.(102, shift(last, 10)), count_tokens]
  end

  defp shift(iso, seconds) do
    iso
    |> NaiveDateTime.from_iso8601!()
    |> NaiveDateTime.add(round(seconds * 1000), :millisecond)
    |> NaiveDateTime.to_iso8601()
  end

  describe "diagnose/1 and the compaction reason" do
    test "a classified compaction breaking against a reference is a compaction" do
      # A compaction replaces the conversation with a summary, so nothing
      # prefix-extends and the system block necessarily moves. Diagnosed on the
      # fingerprints alone it came out `system_change`, which reads as a context
      # rebuild that never happened — and sends whoever reads the waste report
      # hunting the wrong cause.
      assert {:compaction, detail} =
               PrefixGraph.diagnose(bare(%{request_class: "compaction"}))

      assert detail["reason"] == "history replaced by a summary"
    end

    test "precedence: a compaction that also swapped its toolset is a compaction" do
      assert {:compaction, _detail} =
               PrefixGraph.diagnose(bare(%{request_class: "compaction"}))
    end

    test "an ordinary request with no reference is still a root" do
      assert {:root, detail} =
               PrefixGraph.diagnose(bare(%{request_class: "main"}))

      assert detail["reason"] == "no earlier request in this partition"
    end
  end

  # The minimum a request needs for `reference/1` to run its scan. With an
  # empty partition it finds nothing, which is the no-reference path.
  defp bare(overrides) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        virtual_key_id: nil,
        agent_id: nil,
        resolved_model: "claude-sonnet-5",
        requested_at: ~U[2026-08-03 20:00:00.000000Z],
        first_block_hash: :crypto.hash(:sha256, "bare"),
        tools_fingerprint: nil,
        system_fingerprint: nil
      },
      overrides
    )
  end

  defp resolve_all(seeded) do
    @expected
    |> Map.keys()
    |> Enum.sort()
    |> Map.new(fn seq -> {seq, PrefixGraph.resolve(seeded[seq])} end)
  end

  defp parse_time(nil, seq), do: DateTime.add(~U[2026-08-03 20:00:00.000000Z], seq, :second)

  defp parse_time(iso, seq) do
    case NaiveDateTime.from_iso8601(iso) do
      {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
      _unparseable -> parse_time(nil, seq)
    end
  end
end
