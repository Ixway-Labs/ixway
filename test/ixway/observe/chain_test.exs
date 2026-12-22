defmodule Ixway.Observe.ChainTest do
  @moduledoc """
  The chain is only tamper-*evident* if something detects tampering, so each
  of the three edits worth catching is performed against a chain the real
  writer produced, and asserted to be caught: mutate a row, break a back-link,
  remove a row.

  A verifier that passes everything is indistinguishable from one that works,
  which is why the negative cases carry more weight than the positive one.

  Rows are audited through `:since` on this node's real chain rather than by
  re-stamping `chain_id` — `chain_id` is itself a hashed field, so moving rows
  to a private chain would invalidate every hash and the suite would "detect
  tampering" it had caused itself.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Chain, Envelope, Settlement, Writer}

  setup do
    on_exit(fn -> Observe.sync() end)
    # The writer's chain id carries a per-boot fencing suffix, so
    # it is asked for rather than derived from the node name.
    %{chain_id: Writer.chain_id()}
  end

  defp settle!(session_id, routing_decision \\ nil, provenance \\ nil) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      status: :ok,
      stream: false,
      session: %{
        id: session_id,
        agent_id: nil,
        parent: nil,
        source: "client_header",
        provenance: provenance
      },
      request_body: ~s({"model":"chain-verify","messages":[]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      http_status: 200,
      requested_model: "chain-verify",
      resolved_model: "chain-verify",
      backend_id: "b",
      routing_decision: routing_decision,
      egress_path: :passthrough,
      completed_at: DateTime.utc_now()
    })

    Observe.sync()
  end

  # Three consecutive rows from the real writer, plus the instant to scope the
  # audit to exactly them.
  defp settled_chain! do
    since = DateTime.utc_now()
    prefix = "cv-#{System.unique_integer([:positive])}"
    for n <- 1..3, do: settle!("#{prefix}-#{n}")
    %{since: since, prefix: prefix}
  end

  defp verify(chain_id, since), do: Chain.verify(chain_id: chain_id, since: since)

  defp seq_of(prefix, n) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.session_id == ^"#{prefix}-#{n}",
        select: r.chain_seq
    )
  end

  test "a chain the writer produced verifies", %{chain_id: chain_id} do
    %{since: since} = settled_chain!()

    report = verify(chain_id, since)

    assert report.ok?
    assert report.findings == []
    # Coverage is asserted too: a report that audited zero rows would satisfy
    # every assertion above.
    assert report.rows == 3
    assert [%{rows: 3}] = report.chains
  end

  test "client-reported harness evidence is covered by the existing ledger hash", %{
    chain_id: chain_id
  } do
    since = DateTime.utc_now()

    settle!("harness-evidence", nil, %{
      "harness" => %{"name" => "pi", "source" => "client_header"}
    })

    assert %{ok?: true, rows: 1} = verify(chain_id, since)

    Repo.query!(
      "UPDATE gateway_requests SET capture_provenance = jsonb_set(capture_provenance, '{harness,name}', '\"codex\"') WHERE session_id = $1",
      ["harness-evidence"]
    )

    assert %{ok?: false, findings: [%{kind: :hash_mismatch}]} = verify(chain_id, since)
  end

  describe "version 5: what the provider reported serving (ADR-0295)" do
    defp settle_served!(session_id) do
      Observe.emit(%Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: DateTime.utc_now(),
        status: :ok,
        stream: false,
        session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
        request_body: ~s({"model":"chain-verify","messages":[]}),
        response_body:
          ~s({"id":"msg_chain","model":"chain-verify-20261001","usage":{"input_tokens":10,"output_tokens":5,"service_tier":"standard"}}),
        http_status: 200,
        requested_model: "chain-verify",
        resolved_model: "chain-verify",
        backend_id: "b",
        egress_path: :passthrough,
        completed_at: DateTime.utc_now()
      })

      Observe.sync()
    end

    test "the writer hashes served fields under v5 and the verifier detects an edit", ctx do
      since = DateTime.utc_now()
      session = "served-v5-#{System.unique_integer([:positive])}"
      settle_served!(session)

      assert %{
               rows: [
                 [5, "chain-verify-20261001", "response", "standard", "msg_chain", nil]
               ]
             } =
               Repo.query!(
                 "SELECT hash_version, served_model, served_source, served_service_tier, served_response_id, served_config_fingerprint FROM gateway_requests WHERE session_id = $1",
                 [session]
               )

      assert %{ok?: true, rows: 1} = verify(ctx.chain_id, since)

      Repo.query!(
        "UPDATE gateway_requests SET served_model = 'chain-verify-swapped' WHERE session_id = $1",
        [session]
      )

      assert %{ok?: false, findings: [%{kind: :hash_mismatch}]} = verify(ctx.chain_id, since)
    end

    test "a chain mixing v4 and v5 rows verifies row by row, and an edit to either is caught" do
      chain_id = "mixed-v4-v5-#{System.unique_integer([:positive])}"
      since = DateTime.utc_now()

      fields =
        for n <- 1..3 do
          %Envelope{
            ingress_dialect: :openai_chat,
            method: "POST",
            path: "/v1/chat/completions",
            requested_at: DateTime.add(since, n, :millisecond),
            status: :ok,
            stream: false,
            session: %{id: "#{chain_id}-#{n}", source: "client_header"},
            request_body: ~s({"model":"gpt-x","messages":[]}),
            response_body:
              ~s({"id":"chatcmpl-#{n}","model":"gpt-x-2026","system_fingerprint":"fp_#{n}","choices":[]}),
            http_status: 200,
            requested_model: "gpt-x",
            resolved_model: "gpt-x",
            backend_id: "b",
            egress_path: :passthrough,
            completed_at: DateTime.utc_now()
          }
          |> Settlement.prepare()
          |> Map.fetch!(:fields)
        end

      # Row 1 as an earlier build wrote it: v4, before the served columns.
      [first, second, third] = fields

      first =
        first
        |> Map.merge(%{
          served_model: nil,
          served_source: nil,
          served_config_fingerprint: nil,
          served_service_tier: nil,
          served_response_id: nil
        })
        |> stamp_as(%{chain_id: chain_id, seq: 0, prev_hash: nil}, 4)

      second = Chain.stamp(second, %{chain_id: chain_id, seq: 1, prev_hash: first.row_hash})
      third = Chain.stamp(third, %{chain_id: chain_id, seq: 2, prev_hash: second.row_hash})
      assert second.hash_version == 5 and second.served_model == "gpt-x-2026"

      Repo.insert_all("gateway_requests", [first, second, third])

      assert %{ok?: true, rows: 3, unverifiable: []} = Chain.verify(chain_id: chain_id)

      # A v4 row's hash does not cover the served columns; a backfill may
      # write them there, and the chain still verifies.
      Repo.query!(
        "UPDATE gateway_requests SET served_model = 'gpt-x-2026', served_source = 'capture' WHERE chain_id = $1 AND chain_seq = 1",
        [chain_id]
      )

      assert %{ok?: true} = Chain.verify(chain_id: chain_id)

      Repo.query!(
        "UPDATE gateway_requests SET served_config_fingerprint = 'fp_forged' WHERE chain_id = $1 AND chain_seq = 3",
        [chain_id]
      )

      assert %{ok?: false, findings: [%{kind: :hash_mismatch, seq: 3}]} =
               Chain.verify(chain_id: chain_id)
    end

    defp stamp_as(fields, chain, version) do
      row =
        Map.merge(fields, %{
          chain_id: chain.chain_id,
          chain_seq: chain.seq + 1,
          prev_row_hash: chain.prev_hash,
          hash_version: version,
          inserted_at: DateTime.utc_now()
        })

      Map.put(row, :row_hash, Chain.row_hash(row, version))
    end
  end

  test "the database verifier reads every economic field hashed by the real v4 writer", ctx do
    since = DateTime.utc_now()

    settle!("v4-economic-reader", %Ixway.Gateway.RoutingDecision{
      semantic_cache: %{ixway_cost_micro: 17, net_saving_micro: 29},
      economic_admission: %{verdict: "admit", reason: "within_bound"}
    })

    report = verify(ctx.chain_id, since)
    assert report.rows == 1
    assert report.findings == []
  end

  test "mutating a billed field is caught", %{chain_id: chain_id} do
    %{since: since, prefix: prefix} = settled_chain!()

    # The edit an operator would actually make to under-report spend.
    Repo.query!("UPDATE gateway_requests SET cost_usd = 0.01 WHERE session_id = $1", [
      "#{prefix}-2"
    ])

    report = verify(chain_id, since)

    refute report.ok?
    assert [%{kind: :hash_mismatch, seq: seq}] = report.findings
    assert seq == seq_of(prefix, 2)
  end

  test "breaking a back-link is caught", %{chain_id: chain_id} do
    %{since: since, prefix: prefix} = settled_chain!()

    Repo.query!("UPDATE gateway_requests SET prev_row_hash = $2 WHERE session_id = $1", [
      "#{prefix}-3",
      :crypto.hash(:sha256, "forged")
    ])

    report = verify(chain_id, since)

    refute report.ok?
    assert [%{kind: :broken_link}] = report.findings
  end

  test "removing a row is caught", %{chain_id: chain_id} do
    %{since: since, prefix: prefix} = settled_chain!()

    # Deletion is the edit a bare per-row hash cannot see at all: every
    # surviving row still hashes correctly on its own.
    Repo.query!("DELETE FROM gateway_requests WHERE session_id = $1", ["#{prefix}-2"])

    report = verify(chain_id, since)

    refute report.ok?
    assert [%{kind: :sequence_gap}] = report.findings
  end

  test "only the first divergence in a chain is reported", %{chain_id: chain_id} do
    %{since: since, prefix: prefix} = settled_chain!()

    for n <- [2, 3] do
      Repo.query!("UPDATE gateway_requests SET cost_usd = 0.02 WHERE session_id = $1", [
        "#{prefix}-#{n}"
      ])
    end

    # Past a break every later row is suspect for the same reason; listing
    # them all is noise rather than evidence.
    assert [_single] = verify(chain_id, since).findings
  end

  test "a row written under an unknown encoding is not reported as tampering", %{
    chain_id: chain_id
  } do
    # The distinction the whole feature exists to make. When the canonical
    # serialization changes, old rows stop verifying under the new one — an
    # auditor that calls that "tampered" has cried wolf, and the next real
    # finding gets waved off the same way.
    %{since: since, prefix: prefix} = settled_chain!()

    Repo.query!("UPDATE gateway_requests SET hash_version = 99 WHERE session_id = $1", [
      "#{prefix}-2"
    ])

    report = verify(chain_id, since)

    # A coverage gap, not a failed audit. Failing here is how the alarm
    # teaches people to ignore it, and the next real divergence gets waved off
    # the same way.
    assert report.ok?
    assert report.findings == []
    assert [%{kind: :unknown_hash_version, seq: seq}] = report.unverifiable
    assert seq == seq_of(prefix, 2)
  end

  test "an unverifiable row does not hide a real divergence behind it", %{chain_id: chain_id} do
    # The reason unverifiable must not halt the walk. Its stored hash still
    # anchors the next row's back-link, so everything after it is worth
    # checking — and stopping there would let one un-versioned row from years
    # ago mask active tampering forever.
    %{since: since, prefix: prefix} = settled_chain!()

    Repo.query!("UPDATE gateway_requests SET hash_version = 99 WHERE session_id = $1", [
      "#{prefix}-1"
    ])

    Repo.query!("UPDATE gateway_requests SET cost_usd = 999 WHERE session_id = $1", [
      "#{prefix}-3"
    ])

    report = verify(chain_id, since)

    refute report.ok?
    assert [%{kind: :unknown_hash_version}] = report.unverifiable
    assert [%{kind: :hash_mismatch, seq: seq}] = report.findings
    assert seq == seq_of(prefix, 3)
  end

  test "marking a row unverifiable is explicit and permanent", %{chain_id: chain_id} do
    # The escape hatch for an encoding that changed before hash_version was
    # being bumped. It names the rows: there is deliberately no "mark
    # everything that fails" mode, because that is indistinguishable from
    # laundering a tampered row.
    %{since: since, prefix: prefix} = settled_chain!()
    target = seq_of(prefix, 2)

    Repo.query!("UPDATE gateway_requests SET cost_usd = 42 WHERE session_id = $1", [
      "#{prefix}-2"
    ])

    refute verify(chain_id, since).ok?

    assert {:ok, 1} = Chain.mark_unverifiable(chain_id, [target])

    report = verify(chain_id, since)

    # No longer an accusation — but the gap is still reported, forever.
    assert report.ok?
    assert [%{kind: :unknown_hash_version, seq: ^target}] = report.unverifiable
  end

  test "rows record the encoding they were written under", %{chain_id: chain_id} do
    %{since: since} = settled_chain!()

    versions =
      Repo.all(
        from r in "gateway_requests",
          where: r.chain_id == ^chain_id and r.requested_at >= ^since,
          select: r.hash_version
      )

    assert versions != []
    assert Enum.all?(versions, &(&1 == Chain.current_hash_version()))
  end

  test "an unknown chain reports zero coverage rather than success" do
    report = Chain.verify(chain_id: "no-such-chain")

    assert report.ok?
    assert report.rows == 0
    assert [%{rows: 0, from: nil, to: nil}] = report.chains
  end
end
