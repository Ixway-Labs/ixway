defmodule Ixway.Observe.CaptureCompactTest do
  use Ixway.DataCase, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Ixway.CaptureCompact, as: CompactTask

  alias Ixway.Observe.{
    CaptureBody,
    CaptureCodec,
    CaptureCompact,
    CaptureRestore,
    RawCapture,
    Retention
  }

  setup do
    old = System.get_env("IXWAY_CAPTURE_COMPRESSION")
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "false")

    on_exit(fn ->
      if old,
        do: System.put_env("IXWAY_CAPTURE_COMPRESSION", old),
        else: System.delete_env("IXWAY_CAPTURE_COMPRESSION")
    end)

    :ok
  end

  test "the CLI previews before moving bytes and restores compressed forwarded bodies in batches" do
    oban = Application.fetch_env!(:ixway, Oban)
    on_exit(fn -> Application.put_env(:ixway, Oban, oban) end)
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "true")
    forwarded = String.duplicate("forwarded", 600)
    response = String.duplicate("response", 600)
    rows = for n <- 1..2, do: capture("request-#{n}", forwarded, response)

    assert_raise Mix.Error, ~r/invalid execution budget/, fn ->
      CompactTask.run(~w(--seconds 0))
    end

    preview = capture_io(fn -> CompactTask.run([]) end)
    assert %{"inline_forwarded" => 2, "inline_requests" => 2} = Jason.decode!(preview)
    assert CaptureCompact.pending().inline_requests == 2

    args = ~w(--execute --batch 1 --pause-ms 0)
    assert capture_io(fn -> CompactTask.run(args) end) =~ "captures: converted 2"
    assert CaptureCompact.pending().inline_requests == 0

    for row <- rows do
      compact = Repo.reload!(row)
      assert CaptureBody.forwarded_body(compact) == forwarded
      assert CaptureBody.response_body(compact) == response
    end

    capture_io(fn ->
      assert_raise ArgumentError, ~r/disable compressed writes/, fn ->
        CompactTask.run(["--restore" | args])
      end
    end)

    System.put_env("IXWAY_CAPTURE_COMPRESSION", "false")
    assert capture_io(fn -> CompactTask.run(["--restore" | args]) end) =~ "captures: converted 2"

    for row <- rows do
      restored = Repo.reload!(row)
      assert restored.forwarded_body == forwarded
      assert restored.response_body == response
      assert CaptureBody.request_body(restored) == row.request_body
    end
  end

  test "legacy bodies become byte-exact chunks without moving capture or ledger identities" do
    body = "{ \"messages\": [ {\"role\":\"user\",\"content\":\"é ⛰️ literal spacing\"} ] }\n"
    row = capture(body)
    before = Repo.one(from r in "gateway_requests", select: r.row_hash)
    assert {:ok, %{converted: 1, done: true}} = CaptureCompact.captures()
    after_row = Repo.get!(RawCapture, row.id)
    assert after_row.request_body == nil
    assert after_row.inserted_at == row.inserted_at
    assert after_row.id == row.id
    assert CaptureBody.request_body(after_row) == body
    assert after_row.request_bytes == byte_size(body)
    assert Repo.one(from r in "gateway_requests", select: r.row_hash) == before

    assert Repo.all(from c in "capture_chunks", select: c.last_referenced_on) == [
             DateTime.to_date(row.inserted_at)
           ]

    assert {:ok, %{converted: 0, done: true}} = CaptureCompact.captures()
  end

  test "the byte budget and keyset cursor bound work without losing a capture" do
    body = String.duplicate("unchanged bytes", 100)
    a = capture(body)
    b = capture(body)
    {:ok, first} = CaptureCompact.captures(limit: 2, max_bytes: byte_size(body))
    assert first.converted == 1
    refute first.done

    {:ok, second} =
      CaptureCompact.captures(limit: 2, max_bytes: byte_size(body), cursor: first.cursor)

    assert second.converted == 1

    for id <- [a.id, b.id],
        do: assert(CaptureBody.request_body(Repo.get!(RawCapture, id)) == body)
  end

  test "compression retains requests, shaped upstream bodies and responses exactly" do
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "true")

    body =
      ~s({"messages":[{"role":"user","content":"#{String.duplicate("message bytes ", 1000)}"}]})

    forwarded = String.replace(body, "message bytes", "folded bytes")

    response =
      String.duplicate(~s(event: content_block_delta\ndata: {"text":"unchanged"}\n\n), 100)

    row = capture(body, forwarded, response)
    assert {:ok, %{converted: 1}} = CaptureCompact.captures()
    stored = Repo.get!(RawCapture, row.id)
    assert stored.forwarded_body == nil
    assert stored.forwarded_chunks != []
    assert stored.response_codec == 1
    assert byte_size(stored.response_body) < byte_size(response)
    assert CaptureBody.request_body(stored) == body
    assert CaptureBody.forwarded_body(stored) == forwarded
    assert CaptureBody.response_body(stored) == response
    assert Repo.one(from c in "capture_chunks", select: min(c.codec)) == 1
    assert {:ok, %{converted: 0}} = CaptureCompact.captures()
  end

  test "existing chunks compress in place without changing their hash or collection clock" do
    body = String.duplicate("compressible history ", 1000)
    day = ~D[2026-09-30]
    chunks = CaptureBody.chunks(body)
    assert {:ok, 1} = CaptureBody.put_chunks(chunks, day)
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "true")
    assert {:ok, %{converted: 1, done: true}} = CaptureCompact.chunks()
    [{hash, original}] = chunks

    row =
      Repo.one(
        from c in "capture_chunks",
          select: %{hash: c.hash, bytes: c.bytes, codec: c.codec, day: c.last_referenced_on}
      )

    assert row.hash == hash
    assert row.day == day
    assert CaptureCodec.unpack(row.bytes, row.codec) == original
    assert {:ok, 0} = CaptureBody.put_chunks(chunks, Date.add(day, -1))
    assert Repo.one(from c in "capture_chunks", select: c.last_referenced_on) == day
  end

  test "the compressed format can be restored before an older reader or schema rollback" do
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "true")
    body = String.duplicate("capture bytes ", 1000)
    response = String.duplicate("response bytes ", 1000)
    row = capture(body, body <> "forwarded", response)
    assert {:ok, %{converted: 1}} = CaptureCompact.captures()
    assert_raise ArgumentError, fn -> CaptureRestore.captures() end
    System.put_env("IXWAY_CAPTURE_COMPRESSION", "false")
    assert {:ok, %{converted: 1}} = CaptureRestore.captures()
    assert {:ok, %{converted: count}} = CaptureRestore.chunks()
    assert count > 0
    stored = Repo.get!(RawCapture, row.id)
    assert stored.response_codec == 0
    assert stored.response_body == response
    assert stored.forwarded_chunks == nil
    assert stored.forwarded_body == body <> "forwarded"
    assert CaptureBody.request_body(stored) == body
    assert CaptureRestore.pending() == %{captures: 0, chunks: 0}
    assert {:ok, %{converted: 0}} = CaptureRestore.captures()
  end

  test "unknown or corrupt codecs never become plausible response bytes" do
    assert CaptureCodec.pack(nil, true) == {nil, 0}
    random = :crypto.strong_rand_bytes(8192)
    assert CaptureCodec.pack(random, true) == {random, 0}
    assert CaptureCodec.pack("short", true) == {"short", 0}

    ExUnit.CaptureLog.capture_log(fn ->
      assert CaptureCodec.unpack("corrupt", 1) == nil
      assert CaptureCodec.unpack("bytes", 99) == nil
    end)
  end

  test "sweeping converted captures releases their chunks normally" do
    body = String.duplicate("history bytes ", 1000)
    row = capture(body)
    assert {:ok, %{converted: 1}} = CaptureCompact.captures()
    assert Retention.purge_raw_captures(DateTime.add(row.inserted_at, 1, :second)) == 1
    assert Retention.sweep_capture_chunks() == 1
  end

  defp capture(body, forwarded \\ nil, response \\ nil) do
    request = Ecto.UUID.generate()
    now = ~U[2026-09-30 12:00:00.000000Z]

    Repo.insert_all("gateway_requests", [
      %{
        id: Ecto.UUID.dump!(request),
        status: "ok",
        requested_at: now,
        inserted_at: now,
        chain_id: request,
        chain_seq: 1,
        row_hash: :crypto.hash(:sha256, request),
        idempotency_key: :crypto.hash(:sha256, request)
      }
    ])

    %RawCapture{
      id: Ecto.UUID.generate(),
      gateway_request_id: request,
      inserted_at: now,
      method: "POST",
      path: "/v1/messages",
      request_body: body,
      forwarded_body: forwarded,
      response_body: response
    }
    |> Repo.insert!()
  end
end
