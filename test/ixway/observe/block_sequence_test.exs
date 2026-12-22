defmodule Ixway.Observe.BlockSequenceTest do
  @moduledoc """
  A request's input blocks stored as a suffix over an earlier request's
  (ADR-0146).

  The storage changed and no reader's answer may: every test here compares
  a reconstruction against the walk of the body it came from, block for
  block — hash, section, message and block index, visibility and breakpoint.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Blocks, ContentBlock, Derive, DeriveInputReader, Envelope, Retention}
  alias Ixway.Observe.Blocks.{Sequence, Store}
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  setup do
    on_exit(&Observe.sync/0)
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, gateway) end)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))

    {:ok, key, _token} =
      Keys.create_key(%{name: "sequence-#{System.unique_integer([:positive])}"})

    %{key: key}
  end

  describe "a seeded session" do
    test "a bulk read reconstructs the same ordered inputs as individual reads", %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)
      requested = [ids[6], ids[7], ids[3], ids[6], Ecto.UUID.generate()]
      expected = for id <- Enum.uniq(requested), into: %{}, do: {id, Sequence.input_blocks(id)}

      assert Sequence.input_blocks_many(requested) ==
               Map.reject(expected, fn {_id, blocks} -> blocks == [] end)

      assert Enum.any?(expected, fn {_id, blocks} -> blocks != [] end)
    end

    test "the partitioned reader replies to concurrent reads and missing requests", %{key: key} do
      previous = Application.fetch_env(:ixway, DeriveInputReader)
      Application.put_env(:ixway, DeriveInputReader, 4)

      on_exit(fn ->
        case previous do
          {:ok, size} -> Application.put_env(:ixway, DeriveInputReader, size)
          :error -> Application.delete_env(:ixway, DeriveInputReader)
        end
      end)

      ids = SessionFixture.seed(@session, virtual_key_id: key.id)
      requested = Enum.map(3..12, &Map.fetch!(ids, &1)) ++ [Ecto.UUID.generate()]
      expected = Enum.map(requested, &Sequence.input_blocks/1)
      start_supervised!(DeriveInputReader)

      assert Enum.to_list(Task.async_stream(requested, &DeriveInputReader.input_blocks/1)) ==
               Enum.map(expected, &{:ok, &1})
    end

    test "stores what each turn adds, and every walk reads back exactly", %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)

      for exchange <- SessionFixture.load(@session) do
        expected = walked(exchange.request)

        assert reconstruction(ids[exchange.seq]) == expected,
               "exchange #{exchange.seq} does not reconstruct"

        assert_cache_controls(ids[exchange.seq], expected)
      end

      # The reference corpus: 1,161 positions over 15 requests, 193 of them
      # stored. A continuing turn stores the blocks it added — exchange 7 is
      # exchange 6 plus three — and a branch builds on the same base: the
      # cancelled stream (12) and its resend (13) are the same prompt, and 14
      # continues from 12.
      assert sum_lengths() == 1_161
      assert stored_input_rows() == 193

      assert base_of(ids[7]) == {ids[6], 77}
      assert base_of(ids[13]) == {ids[12], 97}
      assert base_of(ids[14]) == {ids[12], 97}
      assert own_rows(ids[7]) == 3
      assert own_rows(ids[13]) == 0

      # Exchange 10 resumes the main loop after the subagent's detour, so it
      # builds on exchange 4 rather than on the subagent's last request.
      assert base_of(ids[10]) == {ids[4], 88}
      assert chain_length(ids[15]) == 7
    end
  end

  describe "a base" do
    test "may be an identical earlier request, which leaves nothing to store", %{key: key} do
      body = fixture_body(6)
      emit("identical-a", body, key)
      emit("identical-b", body, key)

      [first, second] = request_ids(["identical-a", "identical-b"])

      assert base_of(second) == {first, length(walk(body))}
      assert own_rows(second) == 0
      assert reconstruction(second) == walked(Jason.decode!(body))
    end

    test "is never on another key", %{key: key} do
      {:ok, other, _token} = Keys.create_key(%{name: "sequence-other"})

      body = fixture_body(6)
      emit("key-a", body, key)
      emit("key-b", body, other)

      [_first, second] = request_ids(["key-a", "key-b"])

      assert base_of(second) == nil
      assert own_rows(second) == length(walk(body))
    end

    test "is not taken when its chain is already as long as a chain may be", %{key: key} do
      [parent, child] = Enum.map([6, 7], &(fixture_body(&1) |> walk()))
      [parent_id, child_id] = insert_requests(2, key)

      # A sequence whose hash is the parent's, naming a full chain.
      deep_chain = for _n <- 1..Sequence.max_chain(), do: Ecto.UUID.bingenerate()
      hashes = Sequence.hashes(parent, Ecto.UUID.dump!(key.id))

      Repo.insert_all("block_sequences", [
        %{
          gateway_request_id: parent_id,
          len: length(parent),
          chain_ids: deep_chain,
          chain_from: List.duplicate(0, Sequence.max_chain()),
          chain_to: List.duplicate(0, Sequence.max_chain()),
          sequence_hash: hashes.sequence_hash,
          requested_at: DateTime.to_naive(DateTime.utc_now()),
          inserted_at: DateTime.to_naive(DateTime.utc_now())
        }
      ])

      [plan] =
        Sequence.plan(
          [
            %{
              request_id: child_id,
              blocks: child,
              key_id: Ecto.UUID.dump!(key.id),
              requested_at: DateTime.utc_now()
            }
          ],
          DateTime.utc_now()
        )

      refute plan.base_id == parent_id
      assert length(plan.chain_ids) <= Sequence.max_chain()
    end
  end

  describe "a re-walk" do
    test "keeps a layout that still holds, and writes out what was built on one that does not",
         %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)
      twelve = walk(SessionFixture.exchange(@session, 12).request)

      :ok = Store.put(ids[12], twelve, false)
      assert base_of(ids[14]) == {ids[12], 97}

      # Shorter now, so what 13, 14 and 15 inherited through it is not where
      # they recorded it: each is written out before 12 is rewritten.
      :ok = Store.put(ids[12], Enum.drop(twelve, -1), false)

      for seq <- [13, 14, 15] do
        expected = walked(SessionFixture.exchange(@session, seq).request)
        assert base_of(ids[seq]) == nil
        assert chain_length(ids[seq]) == 1
        assert reconstruction(ids[seq]) == expected
        assert_cache_controls(ids[seq], expected)
      end
    end
  end

  describe "retention" do
    test "pruning a base writes out every sequence built on it first", %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)

      # Everything requested before exchange 7 goes: 7's base, and the bases
      # or preambles of several after it.
      before = requested_at(ids[7])
      pruned = Retention.prune_ledger(before)
      assert pruned > 0

      remaining = Repo.all(from r in "gateway_requests", select: type(r.id, Ecto.UUID))
      assert ids[7] in remaining
      refute ids[6] in remaining

      for exchange <- SessionFixture.load(@session), ids[exchange.seq] in remaining do
        expected = walked(exchange.request)

        assert reconstruction(ids[exchange.seq]) == expected,
               "exchange #{exchange.seq} lost blocks with its base"

        assert_cache_controls(ids[exchange.seq], expected)
      end

      # And no retained sequence names a request that is gone.
      assert %{rows: []} =
               Repo.query!("""
               SELECT s.gateway_request_id FROM block_sequences s
               CROSS JOIN LATERAL unnest(s.chain_ids) AS c(id)
               LEFT JOIN gateway_requests r ON r.id = c.id
               WHERE r.id IS NULL
               """)
    end

    test "content a later request inherits is not forgotten while it is still sent", %{key: key} do
      old = DateTime.add(DateTime.utc_now(), -40, :day)
      emit("forget-old", fixture_body(10), key, old)
      emit("forget-new", fixture_body(11), key, DateTime.utc_now())

      [first, second] = request_ids(["forget-old", "forget-new"])
      assert {^first, _len} = base_of(second)

      # Every block the old request carried, the new one carried again today;
      # none of them was written as the new request's own row.
      assert Retention.forget_content(DateTime.add(DateTime.utc_now(), -30, :day)) == 0
      assert Repo.aggregate(from(c in ContentBlock, where: c.content_omitted), :count) == 0

      assert Retention.forget_content(DateTime.add(DateTime.utc_now(), 1, :day)) > 0
    end

    test "both tool-call halves survive alone, and become collectible when released", %{key: key} do
      # Exercise actual settlement/accretion with one call, rather than derive
      # seventeen requests to test one retention edge. The full corpus still
      # qualifies reconstruction, re-walk and pruning in this module.
      body =
        Jason.encode!(%{
          "max_tokens" => 4096,
          "messages" => [
            %{
              "role" => "assistant",
              "content" => [
                %{
                  "type" => "tool_use",
                  "id" => "retained-call",
                  "name" => "Read",
                  "input" => %{"file" => "README.md"}
                }
              ]
            },
            %{
              "role" => "user",
              "content" => [
                %{
                  "type" => "tool_result",
                  "tool_use_id" => "retained-call",
                  "content" => "file content"
                }
              ]
            }
          ]
        })

      emit("tool-only-retention", body, key)
      [request_id] = request_ids(["tool-only-retention"])
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})

      {use_hash, result_hash} =
        Repo.one!(
          from t in "tool_calls",
            select: {t.use_block_hash, t.result_block_hash}
        )

      assert is_binary(use_hash) and is_binary(result_hash) and use_hash != result_hash
      hashes = [use_hash, result_hash]

      # Every other reference gone: only the tool call names these now.
      Repo.delete_all(from r in "request_blocks", where: r.block_hash in ^hashes)
      Repo.delete_all(from m in "message_blocks", where: m.block_hash in ^hashes)
      Repo.delete_all(from a in "token_attributions", where: a.block_hash in ^hashes)

      orphan = :crypto.hash(:sha256, "retention-positive-control")

      Repo.insert!(%ContentBlock{
        hash: orphan,
        block_hash_version: 1,
        block_type: "text",
        section: "messages",
        char_len: 6,
        byte_len: 6,
        first_seen_at: DateTime.utc_now()
      })

      assert Retention.sweep_unreferenced() == 1
      refute Repo.get(ContentBlock, orphan)
      for hash <- hashes, do: assert(Repo.get(ContentBlock, hash))

      Repo.delete_all("tool_calls")
      assert Retention.sweep_unreferenced() == 2
      for hash <- hashes, do: refute(Repo.get(ContentBlock, hash))
    end
  end

  describe "the audit" do
    test "reports a sequence missing a row it names", %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)
      assert audit_findings("block-sequence-integrity") == []

      # One of exchange 12's own rows, which 13, 14 and 15 inherit.
      Repo.delete_all(
        from r in "request_blocks",
          where:
            r.gateway_request_id == type(^ids[12], :binary_id) and r.direction == "input" and
              r.position == 96
      )

      findings = audit_findings("block-sequence-integrity")
      assert length(findings) == 4
      assert Enum.any?(findings, &(&1 =~ "#{ids[14]} reconstructs 99 of its 100 blocks"))
    end

    test "reports a reference to a block that is gone", %{key: key} do
      ids = SessionFixture.seed(@session, virtual_key_id: key.id)
      assert audit_findings("block-reference-integrity") == []

      [hash] =
        Repo.all(
          from r in "request_blocks",
            where: r.gateway_request_id == type(^ids[7], :binary_id) and r.position == 79,
            select: r.block_hash
        )

      Repo.delete_all(from c in ContentBlock, where: c.hash == ^hash)

      assert [finding] = audit_findings("block-reference-integrity")
      assert finding =~ "request_blocks"
    end
  end

  defp audit_findings(id) do
    result = Ixway.Audit.run(nil, only: [id], fingerprint: "sequences")
    Enum.find(result.checks, &(&1.id == id)).findings
  end

  defp reconstruction(request_id) do
    request_id
    |> Sequence.input_query()
    |> select([v], %{
      position: v.position,
      hash: v.block_hash,
      section: v.section,
      message_index: v.message_index,
      block_index: v.block_index,
      prefix_visible: v.prefix_visible,
      cache_control: v.cache_control
    })
    |> Repo.all()
  end

  defp assert_cache_controls(request_id, blocks) do
    expected = for %{cache_control: control} <- blocks, not is_nil(control), do: control
    assert Enum.sort(Sequence.cache_controls(request_id)) == Enum.sort(expected)
  end

  defp walked(request) do
    for block <- Blocks.walk(request) do
      %{
        position: block.position,
        hash: block.hash,
        section: Atom.to_string(block.section),
        message_index: block.message_index,
        block_index: block.block_index,
        prefix_visible: block.prefix_visible,
        cache_control: block.cache_control
      }
    end
  end

  defp walk(body) when is_binary(body), do: body |> Jason.decode!() |> Blocks.walk()
  defp walk(body), do: Blocks.walk(body)

  defp base_of(request_id) do
    case Repo.one!(
           from s in "block_sequences",
             where: s.gateway_request_id == type(^request_id, :binary_id),
             select: {type(s.base_id, Ecto.UUID), s.base_len}
         ) do
      {nil, 0} -> nil
      base -> base
    end
  end

  defp own_rows(request_id) do
    Repo.aggregate(
      from(r in "request_blocks",
        where: r.gateway_request_id == type(^request_id, :binary_id) and r.direction == "input"
      ),
      :count
    )
  end

  defp chain_length(request_id) do
    Repo.one!(
      from s in "block_sequences",
        where: s.gateway_request_id == type(^request_id, :binary_id),
        select: fragment("cardinality(?)", s.chain_ids)
    )
  end

  defp sum_lengths, do: Repo.aggregate("block_sequences", :sum, :len)

  defp stored_input_rows,
    do: Repo.aggregate(from(r in "request_blocks", where: r.direction == "input"), :count)

  defp requested_at(request_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == type(^request_id, :binary_id),
        select: type(r.requested_at, :utc_datetime_usec)
    )
  end

  defp request_ids(sessions) do
    for session <- sessions do
      Repo.one!(
        from r in "gateway_requests",
          where: r.session_id == ^session,
          select: type(r.id, Ecto.UUID)
      )
    end
  end

  defp insert_requests(count, key) do
    for n <- 1..count do
      id = Ecto.UUID.bingenerate()

      Repo.insert_all("gateway_requests", [
        %{
          id: id,
          virtual_key_id: Ecto.UUID.dump!(key.id),
          requested_at: DateTime.utc_now(),
          status: "ok",
          unpriced: true,
          interrupted: false,
          policy_source: "test",
          idempotency_key: :crypto.hash(:sha256, "sequence-#{n}-#{System.unique_integer()}"),
          chain_id: "sequence-test",
          chain_seq: System.unique_integer([:positive]),
          row_hash: :crypto.hash(:sha256, "sequence-row-#{n}"),
          hash_version: 1,
          inserted_at: DateTime.utc_now()
        }
      ])

      id
    end
  end

  defp fixture_body(seq),
    do: @session |> SessionFixture.exchange(seq) |> Map.fetch!(:request) |> Jason.encode!()

  defp emit(session_id, body, key, at \\ DateTime.utc_now()) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: at,
      completed_at: at,
      status: :ok,
      http_status: 200,
      stream: false,
      key: key,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: body,
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "sequence-model",
      resolved_model: "sequence-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end
end
