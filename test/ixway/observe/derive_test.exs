defmodule Ixway.Observe.DeriveTest do
  @moduledoc """
  The derivation job, and the property that makes re-ingestion safe.

  Every derived table must be reproducible from raw capture, which is
  what turns a parser bug into a re-run rather than permanent data loss. That
  only holds if derivation converges, so the load-bearing test here runs the
  job twice and asserts the row is unchanged.

  Oban runs in `:manual` mode under test, so scheduling and execution are
  asserted separately — the enqueue path with `assert_enqueued`, the compute
  path with an inline run.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{Blocks, Derive, Envelope}
  alias Ixway.Observe.Blocks.Store
  alias Ixway.Pricing
  alias Ixway.SessionFixture

  @session "cc-2.1.332-subagent-compaction"

  setup do
    on_exit(&Observe.sync/0)
    :ok
  end

  describe "scheduling" do
    test "a settled request schedules its own derivation" do
      Observe.emit(envelope("derive-schedule"))
      Observe.sync()

      id =
        Repo.one!(
          from r in "gateway_requests",
            where: r.session_id == "derive-schedule",
            select: type(r.id, Ecto.UUID)
        )

      assert_enqueued(worker: Derive, args: %{"request_id" => id, "source" => "settlement"})
    end
  end

  describe "computing" do
    test "writes the prefix edge and converges when run twice" do
      %{ids: ids} = seed_pair()
      child = ids[4]

      run(child)
      first = derived(child)

      assert first.prefix_parent_id == ids[3]
      assert first.prefix_delta == 857
      assert first.prefix_break == nil
      assert first.derive_version == Derive.derive_version()

      # Re-derivation is a re-run, not a second answer. Without this the
      # reingest task would be unsafe to point at history.
      run(child)
      second = derived(child)

      assert {second.prefix_parent_id, second.prefix_delta, second.prefix_break} ==
               {first.prefix_parent_id, first.prefix_delta, first.prefix_break}
    end

    test "records a diagnosed break with its reference" do
      %{ids: ids} = seed_pair()

      run(ids[3])
      row = derived(ids[3])

      assert row.prefix_break == "tools_change"
      assert row.prefix_parent_id == nil
      assert row.prefix_break_detail["reference_id"]
    end

    test "an ineligible request derives to neither a parent nor a break" do
      # Exchange 1 is a 429 with no usage. The schema's exclusivity constraint
      # permits both NULL; what it forbids is claiming both.
      %{ids: ids} = seed_pair()

      run(ids[1])
      row = derived(ids[1])

      assert row.prefix_parent_id == nil
      assert row.prefix_break == nil
      assert row.derived_at
    end

    # ADR-0145. Every non-HOT update of the ledger row writes a new tuple and
    # an entry in each of its ~30 indexes, and the job used to read the same
    # block sequence three times. The findings — attribution, waste, cache
    # truth — are written together, and the input sequence is read once.
    test "writes its findings in one update and reads the block sequence once" do
      %{ids: ids} = seed_pair()
      for seq <- [1, 2, 3], do: run(ids[seq])

      statements = record_queries(fn -> run(ids[4]) end)

      updates =
        Enum.count(statements, fn {source, query} ->
          source == "gateway_requests" and String.starts_with?(query, "UPDATE")
        end)

      block_reads =
        Enum.count(statements, fn {source, query} ->
          source in ["request_blocks", "request_input_blocks"] and
            String.starts_with?(query, "SELECT")
        end)

      # The identity write and the findings: the corpus stores no capture,
      # so accretion (the one update between them) does not run.
      assert updates == 2

      # Neither waits for its WAL to reach disk: the job's completion,
      # committed after them, vouches for both (ADR-0146).
      assert Enum.count(statements, &(elem(&1, 1) == "SET LOCAL synchronous_commit = off")) ==
               2

      # The input sequence, through its reconstruction (ADR-0146), and the
      # response's blocks.
      assert block_reads == 2

      assert [{"gateway_requests", findings_read}] =
               Enum.filter(statements, fn {source, sql} ->
                 source == "gateway_requests" and String.starts_with?(sql, "SELECT") and
                   String.contains?(sql, "cost_line_items")
               end)

      assert String.contains?(findings_read, "FOR NO KEY UPDATE OF")

      row =
        Repo.one!(
          from r in "gateway_requests",
            where: r.id == ^Ecto.UUID.dump!(ids[4]),
            select: %{
              attributed_at: r.attributed_at,
              replay_tokens: r.replay_tokens,
              cache_miss_class: r.cache_miss_class
            }
        )

      refute is_nil(row.attributed_at)
      refute is_nil(row.replay_tokens)
      refute is_nil(row.cache_miss_class)
    end

    test "completed inline derivation skips the duplicate queued write and preserves explicit reingest" do
      %{ids: ids} = seed_pair()
      parent = ids[3]
      run(ids[4])
      first = derived(parent)

      assert first.inline_derive_version == Derive.derive_version()
      assert first.attributed_at
      assert first.derived_at
      assert identity_writes(record_queries(fn -> run_settlement(parent) end)) == 0
      assert derived(parent) == first

      assert identity_writes(record_queries(fn -> run(parent) end)) == 1
      assert is_nil(derived(parent).inline_derive_version)
    end

    test "a queued job finishes findings after a crash left only inline identity" do
      %{ids: ids} = seed_pair()
      parent = ids[3]
      interrupt_derivation(parent, -Derive.derive_version())

      assert derived(parent).attributed_at == nil
      assert identity_writes(record_queries(fn -> run_settlement(parent) end)) == 1
      assert derived(parent).attributed_at
    end

    for {label, marker} <- [interrupted: :running, legacy: nil, reset: 0] do
      test "a child finishes the parent's #{label} derivation before consuming it" do
        %{ids: ids} = seed_pair()
        parent = ids[3]
        interrupt_derivation(parent, unquote(marker))

        run(ids[4])

        assert derived(ids[4]).prefix_parent_id == parent
        assert derived(parent).inline_derive_version == Derive.derive_version()
        assert derived(parent).attributed_at
      end
    end

    @tag :regression
    test "a stale worker cannot replace findings from a newer explicit reingestion" do
      %{ids: ids} = seed_pair()
      id = ids[4]
      run(ids[3])
      owner = self()
      handler = {__MODULE__, id}

      queued =
        Task.async(fn ->
          receive do
            :derive ->
              Derive.perform(%Oban.Job{args: %{"request_id" => id, "source" => "settlement"}})
          end
        end)

      :ok =
        :telemetry.attach(
          handler,
          [:ixway, :repo, :query],
          fn _, _, metadata, _ ->
            sql = metadata.query || ""

            if self() == queued.pid and String.starts_with?(sql, "SELECT") and
                 String.contains?(sql, "raw_captures") and String.contains?(sql, "accreted_at") do
              send(owner, :identity_committed)

              receive do
                :resume -> :ok
              after
                5_000 -> send(owner, :derive_barrier_timeout)
              end
            end
          end,
          nil
        )

      try do
        send(queued.pid, :derive)
        assert_receive :identity_committed, 2_000
        assert derived(id).inline_derive_version == -Derive.derive_version()
        run(id)
        current = derived(id)
        send(queued.pid, :resume)

        assert Task.await(queued) == {:snooze, 1}
        refute_received :derive_barrier_timeout
        assert derived(id) == current
      after
        :telemetry.detach(handler)
      end
    end

    test "a queued job rechecks for inline completion after it has already read the request" do
      %{ids: ids} = seed_pair()
      parent = ids[3]
      test = self()
      handler = {__MODULE__, parent}

      queued =
        Task.async(fn ->
          receive do
            :start -> run_settlement(parent)
          end
        end)

      :ok =
        :telemetry.attach(
          handler,
          [:ixway, :repo, :query],
          fn _, _, metadata, _ ->
            if self() == queued.pid and String.contains?(metadata.query || "", "routing_decision") do
              send(test, :queue_read)

              receive do
                :inline_complete -> :ok
              after
                5_000 -> send(test, :queue_barrier_timeout)
              end
            end
          end,
          nil
        )

      try do
        send(queued.pid, :start)
        assert_receive :queue_read, 2_000
        run(ids[4])
        first = derived(parent)
        assert first.inline_derive_version == Derive.derive_version()
        send(queued.pid, :inline_complete)
        assert :ok = Task.await(queued)
        refute_received :queue_barrier_timeout
        assert derived(parent) == first
      after
        :telemetry.detach(handler)
      end
    end

    test "a request deleted between enqueue and execution is not an error" do
      assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => Ecto.UUID.generate()}})
    end
  end

  defp interrupt_derivation(request_id, :running),
    do: interrupt_derivation(request_id, -Derive.derive_version())

  defp interrupt_derivation(request_id, marker) do
    Repo.update_all(
      from(r in "gateway_requests", where: r.id == type(^request_id, :binary_id)),
      set: [
        derived_at: DateTime.utc_now(),
        derive_version: Derive.derive_version(),
        inline_derive_version: marker,
        cache_miss_class: if(is_integer(marker), do: "unknown")
      ]
    )
  end

  defp record_queries(fun) do
    test = self()
    handler = "derive-statements-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test, {:statement, metadata[:source], metadata[:query] || ""})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    collect([])
  end

  defp collect(acc) do
    receive do
      {:statement, source, query} -> collect([{source, query} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp run(request_id) do
    assert :ok = Derive.perform(%Oban.Job{args: %{"request_id" => request_id}})
  end

  defp run_settlement(request_id) do
    assert :ok =
             Derive.perform(%Oban.Job{
               args: %{"request_id" => request_id, "source" => "settlement"}
             })

    :ok
  end

  defp identity_writes(statements) do
    Enum.count(statements, fn {source, sql} ->
      source == "gateway_requests" and String.starts_with?(sql, "UPDATE") and
        String.contains?(sql, "prefix_parent_id")
    end)
  end

  defp derived(request_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.id == ^Ecto.UUID.dump!(request_id),
        select: %{
          prefix_parent_id: type(r.prefix_parent_id, Ecto.UUID),
          prefix_delta: r.prefix_delta,
          prefix_break: r.prefix_break,
          prefix_break_detail: r.prefix_break_detail,
          derived_at: r.derived_at,
          derive_version: r.derive_version,
          inline_derive_version: r.inline_derive_version,
          attributed_at: r.attributed_at
        }
    )
  end

  # Seeds enough of the corpus for exchange 4 to find exchange 3.
  defp seed_pair do
    {:ok, key, _token} = Keys.create_key(%{name: "derive-#{System.unique_integer([:positive])}"})

    ids =
      for exchange <- SessionFixture.load(@session), exchange.seq in [1, 2, 3, 4], into: %{} do
        blocks = Blocks.walk(exchange.request)
        id = Ecto.UUID.generate()
        usage = exchange.meta["usage"]

        row =
          Map.merge(Store.request_fields(blocks), %{
            id: Ecto.UUID.dump!(id),
            virtual_key_id: Ecto.UUID.dump!(key.id),
            session_id: "derive-corpus",
            agent_id: exchange.meta["agent_id"],
            resolved_model: exchange.meta["resolved_model"],
            status: exchange.meta["status"],
            requested_at: DateTime.add(~U[2026-08-03 20:00:00.000000Z], exchange.seq, :second),
            total_input_tokens: Pricing.total_input(usage),
            usage: usage,
            unpriced: true,
            interrupted: false,
            policy_source: "test",
            idempotency_key: :crypto.hash(:sha256, "derive-#{exchange.seq}"),
            chain_id: "derive-test",
            chain_seq: exchange.seq,
            row_hash: :crypto.hash(:sha256, "derive-row-#{exchange.seq}"),
            hash_version: 1,
            inserted_at: DateTime.utc_now()
          })

        Repo.insert_all("gateway_requests", [row])
        Store.put(id, blocks, false)

        {exchange.seq, id}
      end

    %{ids: ids}
  end

  defp envelope(session_id) do
    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-02 12:00:00.000000Z],
      completed_at: ~U[2026-08-02 12:00:01.000000Z],
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"m","messages":[{"role":"user","content":"hi"}]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "derive-model",
      resolved_model: "derive-model",
      backend_id: "b",
      egress_path: :passthrough
    }
  end
end
