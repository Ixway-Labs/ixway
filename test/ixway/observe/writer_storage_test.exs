defmodule Ixway.Observe.WriterStorageTest do
  @moduledoc """
  How a committed batch reaches storage: the writer is one process per node,
  so what it does serially is the settlement ceiling.

  The load lane measured the ledger insert — the only step the
  chain needs serialized — at 4% of the writer's time, and block storage plus
  raw capture at 95%. Those two now fan out across connections, and derive is
  told about a batch only once all of it is stored: accretion re-walks the
  capture and the prefix graph reads the block rows, so a derive job that ran
  first would read a request that was not there yet.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.Blocks.Sequence

  alias Ixway.Observe.{
    CaptureBody,
    Chain,
    Envelope,
    Ledger,
    Progress,
    RawCapture,
    RequestRecord,
    Settlement,
    Writer
  }

  @session "cc-2.1.332-subagent-compaction"
  @rollups ["ledger_rollups", "spend_rollups"]

  setup do
    on_exit(&Observe.sync/0)

    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    writer = Application.get_env(:ixway, Writer)

    on_exit(fn ->
      Application.put_env(:ixway, Ixway.Gateway, gateway)

      if writer,
        do: Application.put_env(:ixway, Writer, writer),
        else: Application.delete_env(:ixway, Writer)
    end)

    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))
    :ok
  end

  test "capture byte preparation runs without a checked-out storage connection" do
    for concurrency <- [1, 4] do
      Application.put_env(:ixway, Writer, write_concurrency: concurrency)

      settlements =
        for n <- 1..3, do: Settlement.prepare(envelope("off-checkout-#{concurrency}-#{n}", n))

      events = record_capture_checkout(fn -> commit(settlements) end)
      {open, chunks, checkout_count} = capture_checkout_ownership(events)
      assert open == %{}
      assert checkout_count > 0
      assert chunks != []
      assert Enum.all?(chunks, fn {_at, checked_out?} -> not checked_out? end)

      keys = Enum.map(settlements, & &1.fields.idempotency_key)

      captures =
        Repo.all(
          from c in RawCapture,
            join: r in RequestRecord,
            on: r.id == c.gateway_request_id,
            where: r.idempotency_key in ^keys,
            select: c
        )

      assert length(captures) == 3

      # One serial storage group dates all captures with one clock, and each
      # stored chunk uses that capture's date rather than a second clock.
      if concurrency == 1 do
        assert captures |> Enum.map(& &1.inserted_at) |> Enum.uniq() |> length() == 1
      end

      for capture <- captures do
        dates =
          Repo.all(
            from c in "capture_chunks",
              where: c.hash in ^capture.request_chunks,
              select: c.last_referenced_on
          )

        assert dates != []
        assert Enum.all?(dates, &(&1 == DateTime.to_date(capture.inserted_at)))
        assert byte_size(CaptureBody.request_body(capture)) == capture.request_bytes
      end
    end
  end

  test "a failed capture preparation retains every block and other storage groups" do
    Application.put_env(:ixway, Writer, write_concurrency: 4)
    [first | rest] = for n <- 1..8, do: Settlement.prepare(envelope("prepare-failure-#{n}", n))

    # Fault only the capture-only header work after normal settlement has
    # protected and hashed its bytes. It must not cost this group's blocks.
    first = %{
      first
      | envelope: %{first.envelope | request_headers: [{:invalid_header, "synthetic"}]}
    }

    settlements = [first | rest]

    {queries, log} =
      ExUnit.CaptureLog.with_log(fn -> record_queries(fn -> commit(settlements) end) end)

    assert log =~ "observe capture_prepare failed"
    keys = Enum.map(settlements, & &1.fields.idempotency_key)

    rows =
      Repo.all(
        from r in RequestRecord,
          where: r.idempotency_key in ^keys,
          select: {r.idempotency_key, r.id}
      )
      |> Map.new()

    assert map_size(rows) == 8

    for settlement <- settlements do
      stored_hashes =
        rows
        |> Map.fetch!(settlement.fields.idempotency_key)
        |> Sequence.input_blocks()
        |> Enum.map(& &1.hash)

      assert stored_hashes == Enum.map(settlement.blocks, & &1.hash)
    end

    captured =
      Repo.all(
        from c in RawCapture,
          join: r in RequestRecord,
          on: r.id == c.gateway_request_id,
          where: r.idempotency_key in ^keys,
          select: r.idempotency_key
      )

    # Eight requests make four two-request storage groups. The poisoned
    # group's capture preparation fails; the other three groups survive.
    assert length(captured) == 6
    refute first.fields.idempotency_key in captured

    stored_at =
      for {at, source, _pid} <- queries, source in ["raw_captures", "request_blocks"], do: at

    derive_at = for {at, "oban_jobs", _pid} <- queries, do: at
    assert stored_at != []
    assert derive_at != []
    assert Enum.min(derive_at) > Enum.max(stored_at)

    for {_key, request_id} <- rows do
      assert_enqueued(worker: Ixway.Observe.Derive, args: %{"request_id" => request_id})
    end
  end

  test "a batch is stored across connections, and derive hears of it only afterwards" do
    Application.put_env(:ixway, Writer, write_concurrency: 4)

    settlements = for n <- 1..8, do: Settlement.prepare(envelope("storage-#{n}", n))

    queries = record_queries(fn -> commit(settlements) end)

    captures = for {at, "raw_captures", pid} <- queries, do: {at, pid}
    blocks = for {at, "request_blocks", pid} <- queries, do: {at, pid}
    derive = for {at, "oban_jobs", _pid} <- queries, do: at

    assert length(Repo.all(from c in "raw_captures", select: c.id)) == 8

    # Four connections' worth of work, not one process doing eight requests
    # in turn.
    assert captures |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() > 1
    assert blocks |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length() > 1

    last_stored = (captures ++ blocks) |> Enum.map(&elem(&1, 0)) |> Enum.max()
    assert derive != []
    assert Enum.min(derive) > last_stored

    # The rollups ride the same fan-out, beside storage rather than ahead of
    # it on the writer.
    rollups = for {_at, source, pid} <- queries, source in @rollups, do: pid
    assert rollups != []
    refute Process.whereis(Writer) in rollups
  end

  # ADR-0144. 010 and 011 are consecutive turns of one subagent, so the
  # second replays nearly all of the first.
  test "a capture is stored as chunks, and the next turn stores only its new ones" do
    first = Settlement.prepare(envelope("chunked-1", 1, 10))
    second = Settlement.prepare(envelope("chunked-2", 2, 11))

    commit([first])
    after_first = Repo.aggregate("capture_chunks", :count)
    commit([second])
    written = Repo.aggregate("capture_chunks", :count) - after_first

    for settlement <- [first, second] do
      row =
        Repo.one!(
          from c in "raw_captures",
            join: r in "gateway_requests",
            on: r.id == c.gateway_request_id,
            where: r.idempotency_key == ^settlement.fields.idempotency_key,
            select: %{
              request_body: c.request_body,
              request_chunks: c.request_chunks,
              request_sha256: c.request_sha256,
              request_bytes: c.request_bytes
            }
        )

      assert row.request_body == nil
      assert row.request_bytes == byte_size(settlement.envelope.request_body)
      assert CaptureBody.request_body(row) == settlement.envelope.request_body
    end

    assert written > 0
    assert written < length(CaptureBody.chunks(second.envelope.request_body)) / 2
  end

  test "default compression keeps both bodies and shaped upstream bytes readable" do
    request = envelope("compressed-capture", 1, 10)

    response =
      Jason.encode!(%{
        "content" => [%{"type" => "text", "text" => String.duplicate("response ", 1000)}],
        "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
      })

    forwarded = request.request_body <> "\n"

    settlement =
      Settlement.prepare(%{
        request
        | response_body: response,
          shape: %{forwarded_body: forwarded}
      })

    commit([settlement])
    row = Repo.one!(from(c in Ixway.Observe.RawCapture))
    assert row.response_codec == 1
    assert row.forwarded_body == nil
    assert CaptureBody.request_body(row) == settlement.envelope.request_body
    assert CaptureBody.response_body(row) == settlement.envelope.response_body
    assert CaptureBody.forwarded_body(row) == forwarded
    assert Repo.one(from c in "capture_chunks", select: max(c.codec)) == 1

    capture = Ledger.capture(row.gateway_request_id)
    assert capture.request_body == settlement.envelope.request_body
    assert capture.response_body == settlement.envelope.response_body
    assert capture.forwarded_body == forwarded
    assert CaptureBody.response_body(capture) == settlement.envelope.response_body
  end

  # A request settled a moment ago has no block rows to replace, so the
  # delete that makes a re-walk converge is a statement per batch for
  # nothing — 5.7% of Postgres execution on the load lane (ADR-0145).
  test "a settled batch's blocks are inserted without deleting first" do
    settlements = for n <- 1..3, do: Settlement.prepare(envelope("fresh-#{n}", n))

    deletes =
      for {_at, query, _pid} <- record_all_queries(fn -> commit(settlements) end),
          String.starts_with?(query, ~s(DELETE FROM "request_blocks")),
          do: query

    assert deletes == []

    keys = for s <- settlements, do: s.fields.idempotency_key

    assert Repo.one!(
             from b in "request_blocks",
               join: r in "gateway_requests",
               on: r.id == b.gateway_request_id,
               where: r.idempotency_key in ^keys,
               select: count(b.position)
           ) > 0
  end

  # ADR-0146: a capture row was its own statement and its own commit, one
  # WAL flush a request. A group's rows go in together now, and a row
  # Postgres refuses still costs only itself.
  test "a group's captures go in as one statement, and a refused one costs only itself" do
    Application.put_env(:ixway, Writer, write_concurrency: 1)

    settlements = for n <- 1..3, do: Settlement.prepare(envelope("captures-#{n}", n))

    inserts =
      for {_at, query, _pid} <- record_all_queries(fn -> commit(settlements) end),
          String.starts_with?(query || "", ~s(INSERT INTO "raw_captures")),
          do: query

    assert length(inserts) == 1

    # A chunk timing no `bigint` holds: Postgres cannot take this row.
    poison =
      Settlement.prepare(%{envelope("captures-poison", 4) | chunk_timings: [Integer.pow(2, 70)]})

    others = for n <- 5..6, do: Settlement.prepare(envelope("captures-#{n}", n))

    ExUnit.CaptureLog.capture_log(fn -> commit([poison | others]) end)

    captured =
      Repo.all(
        from c in "raw_captures",
          join: r in "gateway_requests",
          on: r.id == c.gateway_request_id,
          select: r.session_id
      )

    assert Enum.sort(captured) == ~w(captures-1 captures-2 captures-3 captures-5 captures-6)
  end

  # ADR-0146: storage is vouched for by the derive jobs the writer inserts
  # after it, so its transactions commit without waiting for their WAL. The
  # ledger is vouched for by nothing after it, and never does.
  test "storage commits without waiting for its WAL; the ledger waits" do
    Application.put_env(:ixway, Writer, write_concurrency: 4)
    settlements = for n <- 1..4, do: Settlement.prepare(envelope("flush-#{n}", n))

    unflushed =
      for {_at, "SET LOCAL synchronous_commit = off", pid} <-
            record_all_queries(fn -> commit(settlements) end),
          do: pid

    assert unflushed != []
    refute Process.whereis(Writer) in unflushed
  end

  test "one connection still stores everything" do
    Application.put_env(:ixway, Writer, write_concurrency: 1)

    settlements = for n <- 1..3, do: Settlement.prepare(envelope("serial-#{n}", n))
    commit(settlements)

    ids = for s <- settlements, do: s.fields.idempotency_key

    stored =
      Repo.all(
        from r in "gateway_requests",
          join: c in "raw_captures",
          on: c.gateway_request_id == r.id,
          where: r.idempotency_key in ^ids,
          select: count(c.id)
      )

    assert stored == [3]
  end

  test "a batch's ledger rows go in as one statement, in one transaction" do
    settlements = for n <- 1..5, do: Settlement.prepare(envelope("ledger-#{n}", n))
    writer = Process.whereis(Writer)

    kinds =
      for {_at, query, pid} <- record_all_queries(fn -> commit(settlements) end),
          pid == writer,
          do: kind(query)

    # One statement for the batch, not a round trip per row into a table
    # with thirty indexes.
    assert Enum.count(kinds, &(&1 == :ledger)) == 1

    keys = for s <- settlements, do: s.fields.idempotency_key

    assert Repo.aggregate(
             from(r in "gateway_requests", where: r.idempotency_key in ^keys),
             :count
           ) ==
             5

    first = Enum.find_index(kinds, &(&1 == :ledger))
    last = length(kinds) - 1 - (kinds |> Enum.reverse() |> Enum.find_index(&(&1 == :ledger)))

    # Opened before the first row and not committed until after the last:
    # one WAL flush for the batch, where each row used to wait on its own.
    assert kinds |> Enum.take(first) |> Enum.reject(&(&1 == :other)) |> List.last() == :begin
    refute :commit in Enum.slice(kinds, first..last)
  end

  test "a batch replaying settled envelopes skips them and keeps the chain whole" do
    # The envelopes below are requested up to three seconds ago.
    since = DateTime.add(DateTime.utc_now(), -60, :second)
    [a, b, c] = for n <- 1..3, do: Settlement.prepare(envelope("replay-#{n}", n))

    commit([a, b])
    # A retried batch re-commits rows that already landed, and one batch can
    # carry the same envelope twice.
    commit([a, c, c])

    keys = for s <- [a, b, c], do: s.fields.idempotency_key

    settled =
      Repo.all(
        from r in "gateway_requests",
          where: r.idempotency_key in ^keys,
          select: r.idempotency_key
      )

    assert Enum.sort(settled) == Enum.sort(keys)

    report = Chain.verify(chain_id: Writer.chain_id(), since: since)
    assert report.ok?
    assert report.findings == []
    assert report.rows >= 3
  end

  test "a failed capture never logs protected body bytes from the database exception" do
    sentinel = "synthetic-observation-content-must-stay-out-of-error-logs"

    settlement =
      envelope("log-privacy", 1)
      |> Map.put(
        :response_body,
        Jason.encode!(%{"content" => [%{"type" => "text", "text" => sentinel}]})
      )
      |> Settlement.prepare()

    Repo.query!(
      "ALTER TABLE raw_captures ADD CONSTRAINT writer_log_privacy CHECK (FALSE) NOT VALID"
    )

    log = ExUnit.CaptureLog.capture_log(fn -> commit([settlement]) end)
    assert log =~ "observe raw_capture failed"
    refute log =~ sentinel
    refute log =~ Base.encode16(sentinel, case: :lower)
    refute log =~ "Failing row contains"

    assert Repo.exists?(
             from r in RequestRecord,
               where: r.idempotency_key == ^settlement.fields.idempotency_key
           )
  end

  test "a row Postgres refuses costs itself, not the rest of its batch" do
    [first, poisoned, last] = for n <- 1..3, do: Settlement.prepare(envelope("poison-#{n}", n))

    # Longer than the column, so Postgres refuses the row — and inside a
    # transaction that refusal aborts every statement after it.
    poisoned = put_in(poisoned.fields.baseline_model, String.duplicate("x", 300))

    ExUnit.CaptureLog.capture_log(fn -> commit([first, poisoned, last]) end)

    keys = for s <- [first, poisoned, last], do: s.fields.idempotency_key

    settled =
      Repo.all(
        from r in "gateway_requests", where: r.idempotency_key in ^keys, select: r.idempotency_key
      )

    assert Enum.sort(settled) ==
             Enum.sort([first.fields.idempotency_key, last.fields.idempotency_key])
  end

  # Independent OTP session: arities/caller MFAs only, with no arguments,
  # returns, bodies or process dumps. Default checkout/1 is not traced, so
  # its tail wrapper cannot make ownership appear to outlive checkout/2.
  defp record_capture_checkout(fun) do
    session = :trace.session_create(:writer_capture_checkout_test, self(), [])

    try do
      for mfa <- [{Repo, :checkout, 2}, {CaptureBody, :chunks, 1}] do
        assert :trace.function(session, mfa, [{:_, [], [{:message, {:caller}}]}], [:local]) == 1
      end

      roots =
        [Process.whereis(Writer), Process.whereis(Writer.TaskSupervisor)] ++
          Task.Supervisor.children(Writer.TaskSupervisor)

      flags = [:call, :arity, :return_to, :monotonic_timestamp, :set_on_spawn]
      for pid <- roots, do: :trace.process(session, pid, true, flags)
      fun.()
      :trace.process(session, :all, false, [:all])
      delivered = :trace.delivered(session, :all)
      assert_receive {:trace_delivered, :all, ^delivered}, 1_000
      collect_capture_checkout([])
    after
      :trace.session_destroy(session)
    end
  end

  defp collect_capture_checkout(acc) do
    receive do
      {:trace_ts, pid, :call, {Repo, :checkout, 2}, caller, at} ->
        collect_capture_checkout([{:checkout, pid, caller, at} | acc])

      {:trace_ts, pid, :call, {CaptureBody, :chunks, 1}, caller, at} ->
        collect_capture_checkout([{:chunks, pid, caller, at} | acc])

      {:trace_ts, pid, :return_to, target, at} ->
        collect_capture_checkout([{:return, pid, target, at} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp capture_checkout_ownership(events) do
    Enum.reduce(events, {%{}, [], 0}, fn
      {:checkout, pid, caller, _at}, {open, chunks, count} ->
        {Map.put(open, pid, caller), chunks, count + 1}

      {:chunks, pid, _caller, at}, {open, chunks, count} ->
        {open, [{at, Map.has_key?(open, pid)} | chunks], count}

      {:return, pid, target, _at}, {open, chunks, count} ->
        open = if Map.get(open, pid) == target, do: Map.delete(open, pid), else: open
        {open, chunks, count}
    end)
  end

  defp kind("begin"), do: :begin
  defp kind("commit"), do: :commit
  defp kind(~s(INSERT INTO "gateway_requests") <> _rest), do: :ledger
  defp kind(_query), do: :other

  defp record_all_queries(fun) do
    test = self()
    handler = "writer-ledger-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test, {:query, System.unique_integer([:monotonic]), metadata[:query], self()})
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

  # A direct commit bypasses `Observe.emit/1`, so it accounts for its own
  # envelopes; otherwise the settled counter runs ahead of accepted and a
  # later test's `sync/0` returns before its row exists.
  defp commit(settlements) do
    Enum.each(settlements, fn _settlement -> Progress.accept() end)
    assert :ok = Writer.commit(settlements)
  end

  defp record_queries(fun) do
    test = self()
    handler = "writer-storage-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        source = metadata[:source] || raw_source(metadata[:query])

        if source in ["raw_captures", "request_blocks", "oban_jobs" | @rollups] and
             String.starts_with?(metadata[:query] || "", "INSERT") do
          send(test, {:query, System.unique_integer([:monotonic]), source, self()})
        end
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

  # Block rows go in as one raw `INSERT … SELECT FROM unnest(…)` statement
  # (ADR-0146), which carries no Ecto source.
  defp raw_source("INSERT INTO " <> rest), do: rest |> String.split() |> hd()
  defp raw_source(_query), do: nil

  defp collect(acc) do
    receive do
      {:query, at, source, pid} -> collect([{at, source, pid} | acc])
    after
      0 -> Enum.sort(acc)
    end
  end

  defp envelope(session_id, n, seq \\ nil) do
    exchange = Ixway.SessionFixture.exchange(@session, seq || 3 + rem(n, 3))

    %Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.add(DateTime.utc_now(), -n, :second),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: Jason.encode!(exchange.request),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "writer-storage-model",
      resolved_model: "writer-storage-model",
      backend_id: "b",
      egress_path: :passthrough
    }
  end
end
