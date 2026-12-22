defmodule Ixway.Observe.PipelineTest do
  @moduledoc """
  The Broadway ingest pipeline that replaced the original buffer.

  The behavioural tests here predate the replacement and are unchanged on
  purpose — passing them against a completely different topology is the parity
  evidence that the swap preserved the ledger.

  The concurrency tests are new, and they exist because the new design
  introduced a risk the old one could not have: processors now run `N` wide
  against a chain that admits exactly one writer. If that split were wrong,
  rows would collide on `(chain_id, chain_seq)` and be silently dropped — the
  original buffer's failure mode where the proxy keeps serving while nothing is billed.
  """

  # Shares the global pipeline processes and ETS tables; shared-mode sandbox
  # lets the writer persist inside this test's transaction.
  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, Pipeline, Progress, RequestRecord, Settlement, Writer}
  alias Ixway.Observe.Pipeline.Producer

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp envelope(overrides) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: ~U[2026-08-02 12:00:00.000000Z],
        status: :ok,
        stream: false,
        session: %{
          id: "buffer-test-session",
          agent_id: nil,
          parent: nil,
          source: "client_header"
        },
        request_body: ~s({"model":"m","messages":[]}),
        response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
        http_status: 200,
        requested_model: "buffer-test-model",
        resolved_model: "buffer-test-model",
        backend_id: "b",
        egress_path: :passthrough,
        completed_at: ~U[2026-08-02 12:00:01.000000Z]
      },
      overrides
    )
  end

  test "a replayed envelope is deduped and does not advance the hash chain" do
    first = envelope(response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}))

    Ixway.Observe.emit(first)
    Observe.sync()

    rows = fetch_rows()
    assert [%{chain_seq: seq_a}] = rows

    # Byte-identical replay: same idempotency inputs.
    Ixway.Observe.emit(first)
    Observe.sync()

    assert [%{chain_seq: ^seq_a}] = fetch_rows()

    # A genuinely different envelope (client retry: new response bytes and
    # started_at) is a new row, chained directly after — no gap from the
    # deduped replay in between.
    retry =
      envelope(
        requested_at: ~U[2026-08-02 12:00:05.000000Z],
        response_body: ~s({"usage":{"input_tokens":10,"output_tokens":9}})
      )

    Ixway.Observe.emit(retry)
    Observe.sync()

    rows = fetch_rows()
    assert length(rows) == 2
    [row_a, row_b] = Enum.sort_by(rows, & &1.chain_seq)
    assert row_b.chain_seq == row_a.chain_seq + 1
    assert row_b.prev_row_hash == row_a.row_hash
  end

  test "usage NULLs are preserved, never coerced to zero" do
    Ixway.Observe.emit(
      envelope(
        response_body: ~s({"usage":{"output_tokens":7}}),
        requested_at: ~U[2026-08-02 13:00:00.000000Z]
      )
    )

    Observe.sync()

    [row] = fetch_rows()
    assert row.usage["output_tokens"] == 7
    assert is_nil(row.usage["input_tokens"])
    assert is_nil(row.usage["cache_read_tokens"])
  end

  test "a body shed past the degrade watermark settles marked, with usage and no blocks" do
    walked = envelope(requested_at: ~U[2026-08-02 14:00:00.000000Z])

    # The degrade itself, driven through the producer callback with a
    # watermark of zero; the running pipeline then settles what it produced.
    original = Application.get_env(:ixway, Pipeline, [])
    Application.put_env(:ixway, Pipeline, Keyword.put(original, :degrade_queue_envelopes, 0))

    {:noreply, [], state} =
      Producer.handle_cast(
        {:push, envelope(requested_at: ~U[2026-08-02 14:00:01.000000Z])},
        %{queue: :queue.new(), size: 0, bytes: 0, demand: 0}
      )

    Application.put_env(:ixway, Pipeline, original)
    {{:value, {shed, _bytes}}, _rest} = :queue.out(state.queue)

    Ixway.Observe.emit(walked)
    Ixway.Observe.emit(shed)
    Observe.sync()

    rows = Map.new(fetch_rows(), &{&1.requested_at, &1})
    walked_row = rows[~U[2026-08-02 14:00:00.000000Z]]
    shed_row = rows[~U[2026-08-02 14:00:01.000000Z]]

    assert walked_row.request_body_shed == false
    assert shed_row.request_body_shed == true
    assert shed_row.first_block_hash == nil
    assert shed_row.usage["input_tokens"] == 10
    # The marker is observation state, not capture identity.
    assert shed_row.capture_provenance == walked_row.capture_provenance
  end

  describe "concurrency against a single-writer chain" do
    test "many envelopes at once produce a contiguous, correctly-linked chain" do
      # The whole point of the Broadway split: preparation fans out, chaining
      # does not. If the batcher were not pinned to one, or if the chain stamp
      # leaked into a processor, this is where it would show — as a gap, a
      # duplicate seq, or a broken back-link.
      count = 60

      for index <- 1..count do
        Observe.emit(
          envelope(
            session: %{
              id: "concurrent-session",
              agent_id: nil,
              parent: nil,
              source: "client_header"
            },
            requested_at: DateTime.add(~U[2026-08-02 14:00:00.000000Z], index, :second)
          )
        )
      end

      Observe.sync()

      rows =
        RequestRecord
        |> where([r], r.session_id == "concurrent-session")
        |> order_by([r], asc: r.chain_seq)
        |> Repo.all()

      assert length(rows) == count

      seqs = Enum.map(rows, & &1.chain_seq)
      assert seqs == Enum.to_list(List.first(seqs)..List.last(seqs)), "chain gapped or duplicated"

      # Every row's back-link points at its predecessor's hash. This is the
      # property `mix ixway.verify_chain` audits, asserted under concurrency.
      rows
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.each(fn [previous, current] ->
        assert current.prev_row_hash == previous.row_hash
      end)
    end

    test "sync waits for processing of a fixed successful fixture cohort" do
      # No concurrent ingress and no injected failures in this fixture. A SQL
      # assertion establishes persistence separately from the processing wait.
      for index <- 1..25 do
        Observe.emit(
          envelope(
            session: %{id: "barrier-session", agent_id: nil, parent: nil, source: "client_header"},
            requested_at: DateTime.add(~U[2026-08-02 15:00:00.000000Z], index, :second)
          )
        )
      end

      Observe.sync()

      assert Repo.aggregate(where(RequestRecord, [r], r.session_id == "barrier-session"), :count) ==
               25
    end

    test "a pending batch keeps its credit until the writer replies while sync stays bounded" do
      Observe.sync()
      accepted_before = Progress.accepted()
      settled_before = Progress.settled()
      writer = Process.whereis(Writer)

      settlement =
        envelope(
          session: %{
            id: "late-commit-session",
            agent_id: nil,
            parent: nil,
            source: "client_header"
          },
          requested_at: ~U[2026-08-02 15:30:00.000000Z]
        )
        |> Settlement.prepare()

      messages = [Producer.transform(settlement, [])]
      session = :trace.session_create(:ixway_writer_commit_deadline_test, self(), [])

      task =
        Task.async(fn ->
          receive do
            :commit ->
              Progress.accept()
              Pipeline.handle_batch(:default, messages, nil, nil)
          end
        end)

      try do
        # Emit only the timeout scalar. The settlement and message arguments
        # never become trace payloads, even in this credential-free fixture.
        assert :trace.function(
                 session,
                 {GenServer, :call, 3},
                 [{[Writer, :_, :"$1"], [], [{:message, :"$1"}]}],
                 [:local]
               ) == 1

        assert :trace.process(session, task.pid, true, [:call, :arity]) == 1
        :ok = :sys.suspend(writer)
        send(task.pid, :commit)
        task_pid = task.pid

        assert_receive {:trace, ^task_pid, :call, {GenServer, :call, 3}, :infinity}, 1_000
        assert Progress.accepted() == accepted_before + 1
        assert Progress.settled() == settled_before
        assert Task.yield(task, 0) == nil

        assert {:timeout, _call} = catch_exit(Writer.sync(1))
      after
        # This also balances the credit when the old finite-timeout contract
        # fails the assertion: resume, finish the one accepted commit, then
        # destroy instrumentation. No configuration or global timeout changes.
        :ok = :sys.resume(writer)
        send(task.pid, :commit)

        try do
          assert Task.await(task, 5_000) == messages
          assert Progress.accepted() == accepted_before + 1
          assert Progress.settled() == settled_before + 1
        after
          :trace.session_destroy(session)
        end
      end

      Observe.sync(5_000)
      assert Repo.exists?(where(RequestRecord, [r], r.session_id == "late-commit-session"))
    end

    test "a poison envelope is dropped loudly without stalling the pipeline" do
      # `prepare/1` raises on an unknown dialect. The failure must advance the
      # settled counter, or every later `sync/0` in the suite waits forever for
      # a row that is never coming — a hang that would surface far from its
      # cause.
      accepted_before = Progress.accepted()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Observe.emit(envelope(ingress_dialect: :no_such_dialect))
          Observe.emit(envelope(requested_at: ~U[2026-08-02 16:00:00.000000Z]))

          Observe.sync(5_000)
        end)

      assert log =~ "observe pipeline dropped an envelope"

      # Both envelopes left the pipeline: the good one as a row, the poison one
      # as a drop.
      assert Progress.settled() >= accepted_before + 2

      # The healthy envelope behind the poison one still landed.
      assert Repo.exists?(
               where(RequestRecord, [r], r.requested_at == ^~U[2026-08-02 16:00:00.000000Z])
             )
    end
  end

  defp fetch_rows do
    Repo.all(from r in RequestRecord, where: r.session_id == "buffer-test-session")
  end
end
