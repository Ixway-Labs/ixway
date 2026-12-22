defmodule Ixway.Observe.BlocksStoreTest do
  @moduledoc """
  Block persistence, and the property that makes the observation plane usable
  in a deployment that keeps no prompts.

  Raw capture is per-key, time-boxed, and off by default. If the
  derivation layer could only run from retained bytes it would produce nothing
  in exactly the deployments it is meant to serve. The resolution is
  that **identity is not content**: hashes, positions and lengths are metadata
  computed from bytes in hand, and only the payload is policy-gated.

  The load-bearing test here is `derives identically with capture off` — if it
  ever fails, the enterprise story is gone and the failure would otherwise show
  up as an empty flame graph rather than as a bug.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe

  alias Ixway.Observe.{Blocks, ContentBlock, Envelope, Progress, RequestBlock, Retention}
  alias Ixway.Observe.Blocks.Sequence

  @session "cc-2.1.332-subagent-compaction"

  setup do
    on_exit(&Observe.sync/0)
    original = Application.get_env(:ixway, Ixway.Gateway)
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, original) end)
    :ok
  end

  defp set_capture(enabled?) do
    config = Application.get_env(:ixway, Ixway.Gateway, [])
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(config, :raw_capture, enabled?))
  end

  defp emit(session_id, request_body) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: ~U[2026-08-02 12:00:00.000000Z],
      completed_at: ~U[2026-08-02 12:00:01.000000Z],
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: request_body,
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "block-store-model",
      resolved_model: "block-store-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp request_id(session_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.session_id == ^session_id,
        select: type(r.id, Ecto.UUID)
    )
  end

  defp fixture_body(seq) do
    @session |> Ixway.SessionFixture.exchange(seq) |> Map.fetch!(:request) |> Jason.encode!()
  end

  describe "identity is written regardless of capture policy" do
    test "derives identically with capture off" do
      body = fixture_body(3)

      set_capture(true)
      emit("capture-on", body)

      set_capture(false)
      emit("capture-off", body)

      on_hashes = block_hashes(request_id("capture-on"))
      off_hashes = block_hashes(request_id("capture-off"))

      # The whole point: the prefix graph sees the same request either way.
      assert on_hashes == off_hashes
      assert length(on_hashes) == 86

      # And the ledger row carries the derived columns either way, so the
      # candidate scan never depends on capture or on a deriver having run.
      for session <- ~w(capture-on capture-off) do
        row = derived_row(session)
        assert row.first_block_hash == hd(on_hashes)
        assert row.block_count == 86
        assert row.block_hash_version == Blocks.hash_version()
      end
    end

    test "content is stored only when policy allows, and says which" do
      set_capture(false)
      emit("no-content", fixture_body(4))

      omitted = Repo.all(from c in ContentBlock, where: c.content_omitted, select: c.hash)
      assert omitted != []

      blocks = Repo.all(from c in ContentBlock, where: c.hash in ^omitted)
      assert Enum.all?(blocks, &is_nil(&1.content))
      assert Enum.all?(blocks, &is_nil(&1.preview))

      # Identity survives in full — this is what retention must never break.
      assert Enum.all?(blocks, &(&1.char_len > 0))
      assert Enum.all?(blocks, &(byte_size(&1.hash) == 32))
    end

    test "a block first seen under a no-capture key is filled in later" do
      # Otherwise the ON CONFLICT DO NOTHING upsert would leave it permanently
      # blank for content we are in fact allowed to hold.
      body = fixture_body(4)

      set_capture(false)
      emit("first-omitted", body)

      set_capture(true)
      emit("then-allowed", body)

      assert Repo.aggregate(from(c in ContentBlock, where: c.content_omitted), :count) == 0
    end
  end

  describe "put_batch" do
    test "one batch writes many requests, preferring content when any entry allows" do
      body = fixture_body(3)

      set_capture(false)
      emit("batch-a", body)
      emit("batch-b", body)

      blocks = body |> Jason.decode!() |> Blocks.walk()
      hashes = Enum.map(blocks, & &1.hash)

      omitted = from(c in ContentBlock, where: c.content_omitted and c.hash in ^hashes)
      assert Repo.aggregate(omitted, :count) > 0

      rows_before = Repo.aggregate(RequestBlock, :count)

      :ok =
        Blocks.Store.put_batch([
          {request_id("batch-a"), blocks, true, :input},
          {request_id("batch-b"), blocks, false, :input}
        ])

      # The capturing entry wins for the shared hashes — the same state
      # per-request put/4 converges to via the backfill, in one batch.
      assert Repo.aggregate(omitted, :count) == 0

      # Delete-then-insert converged: re-putting the same walks left the
      # request_blocks row count unchanged.
      assert Repo.aggregate(RequestBlock, :count) == rows_before
    end
  end

  describe "blocks already stored" do
    # Every turn replays the whole conversation, so nearly every block a
    # request carries was stored by the turn before it. Encoding each one's
    # content again and shipping it to Postgres to be discarded on conflict
    # was most of the writer's block time in the load lane.
    test "are not sent again; only the new block is" do
      set_capture(true)
      body = fixture_body(4)
      emit("known", body)

      blocks = body |> Jason.decode!() |> Blocks.walk()
      known = MapSet.new(blocks, & &1.hash)
      [first | rest] = blocks
      fresh = %{first | hash: :crypto.hash(:sha256, "not stored yet")}

      inserts =
        record_content_inserts(fn ->
          :ok = Blocks.Store.put(request_id("known"), [fresh | rest], true)
        end)

      assert [params] = inserts
      assert fresh.hash in params
      refute Enum.any?(params, &(is_binary(&1) and MapSet.member?(known, &1)))

      assert Repo.get(ContentBlock, fresh.hash).content != nil
    end
  end

  describe "idempotence" do
    test "re-deriving a request converges rather than accumulating" do
      set_capture(true)
      emit("converge", fixture_body(4))

      id = request_id("converge")
      before = Repo.aggregate(from(r in RequestBlock, where: r.gateway_request_id == ^id), :count)

      blocks =
        @session |> Ixway.SessionFixture.exchange(4) |> Map.fetch!(:request) |> Blocks.walk()

      :ok = Blocks.Store.put(id, blocks, true)
      :ok = Blocks.Store.put(id, blocks, true)

      after_count =
        Repo.aggregate(from(r in RequestBlock, where: r.gateway_request_id == ^id), :count)

      assert after_count == before
    end
  end

  describe "retention" do
    test "forgetting content keeps every block and its identity" do
      set_capture(true)
      emit("forgettable", fixture_body(4))

      before = Repo.all(from c in ContentBlock, select: {c.hash, c.char_len}) |> Enum.sort()
      assert before != []

      forgotten = Retention.forget_content(~U[2030-01-01 00:00:00.000000Z])
      assert forgotten > 0

      after_rows = Repo.all(from c in ContentBlock, select: {c.hash, c.char_len}) |> Enum.sort()

      # Identity is bit-for-bit unchanged, so nothing derived from it moves.
      assert after_rows == before
      assert Repo.aggregate(from(c in ContentBlock, where: not c.content_omitted), :count) == 0
      assert Repo.aggregate(from(c in ContentBlock, where: is_nil(c.content)), :count) > 0
    end

    test "a still-referenced block cannot be swept" do
      set_capture(true)
      emit("referenced", fixture_body(4))

      assert Retention.sweep_unreferenced() == 0
      assert Repo.aggregate(ContentBlock, :count) > 0
    end

    test "stats distinguish held, omitted and forgotten" do
      set_capture(true)
      emit("stats", fixture_body(4))

      held = Retention.stats()
      assert held.with_content > 0
      assert held.forgotten == 0

      Retention.forget_content(~U[2030-01-01 00:00:00.000000Z])

      swept = Retention.stats()
      assert swept.with_content == 0
      assert swept.forgotten == held.with_content
    end
  end

  test "progress accounting is unaffected by the new side effect" do
    # Block storage is isolated like capture and spend: it must not be able to
    # wedge the pipeline or the sync barrier.
    before = Progress.settled()
    set_capture(true)
    emit("isolated", fixture_body(4))

    assert Progress.settled() > before
  end

  defp record_content_inserts(fun) do
    test = self()
    handler = "blocks-store-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ixway, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata[:source] == "content_blocks" and
             String.starts_with?(metadata[:query] || "", "INSERT") do
          send(test, {:content_insert, metadata.params})
        end
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    collect_inserts([])
  end

  defp collect_inserts(acc) do
    receive do
      {:content_insert, params} -> collect_inserts([params | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The reconstruction, not the request's own rows: a request stores only
  # what its base does not supply (ADR-0146).
  defp block_hashes(request_id) do
    request_id |> Sequence.input_query() |> select([v], v.block_hash) |> Repo.all()
  end

  defp derived_row(session_id) do
    Repo.one!(
      from r in "gateway_requests",
        where: r.session_id == ^session_id,
        select: %{
          first_block_hash: r.first_block_hash,
          block_count: r.block_count,
          block_hash_version: r.block_hash_version,
          total_input_tokens: r.total_input_tokens
        }
    )
  end
end
