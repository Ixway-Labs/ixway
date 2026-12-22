defmodule Ixway.Observe.ChainResilienceTest do
  @moduledoc """
  Regressions for the two ways ingest used to wedge permanently: chain state
  advancing after side effects rather than with the insert, and a rescued
  failure leaving the in-memory chain position behind the database.

  Both produced the same catastrophic shape — one poison request, then every
  later request silently unrecorded and unbilled while the proxy kept
  serving — so they are pinned with explicit failure injection.
  """

  use Ixway.DataCase, async: false

  @moduletag :regression

  import ExUnit.CaptureLog

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RequestRecord}

  setup do
    on_exit(fn -> Observe.sync() end)
    :ok
  end

  defp envelope(session_id, overrides \\ []) do
    struct!(
      %Envelope{
        ingress_dialect: :anthropic,
        method: "POST",
        path: "/v1/messages",
        requested_at: DateTime.utc_now(),
        status: :ok,
        stream: false,
        session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
        request_body: ~s({"model":"chain-test","messages":[]}),
        response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
        http_status: 200,
        requested_model: "chain-test-model",
        resolved_model: "chain-test-model",
        backend_id: "b",
        egress_path: :passthrough,
        completed_at: DateTime.utc_now()
      },
      overrides
    )
  end

  defp emit_and_sync(envelope) do
    Observe.emit(envelope)
    Observe.sync()
  end

  defp rows(prefix) do
    Repo.all(
      from r in RequestRecord,
        where: like(r.session_id, ^(prefix <> "%")),
        order_by: r.chain_seq
    )
  end

  test "a request whose capture insert fails still records the ledger row and does not wedge ingest" do
    prefix = "wedge-#{System.unique_integer([:positive])}"

    # A path far beyond any varchar bound, and non-UTF8 header bytes: both
    # are legal on the wire and both used to blow up the capture insert
    # *after* the ledger row committed.
    poison =
      envelope("#{prefix}-poison",
        path: "/v1/messages?" <> String.duplicate("x", 4000),
        request_headers: [{"x-weird", <<0xFF, 0xFE>>}]
      )

    log =
      capture_log(fn ->
        emit_and_sync(poison)
        emit_and_sync(envelope("#{prefix}-after-1"))
        emit_and_sync(envelope("#{prefix}-after-2"))
      end)

    assert log =~ "observe raw_capture failed"

    recorded = rows(prefix)

    # The requests after the poison one are the whole point: before the fix
    # they were silently dropped forever.
    assert length(recorded) == 3

    assert Enum.map(recorded, & &1.session_id) |> Enum.sort() == [
             "#{prefix}-after-1",
             "#{prefix}-after-2",
             "#{prefix}-poison"
           ]

    # Prove the capture failure was exercised and later storage recovered.
    # A writer that skips every capture must not pass a ledger-only check.
    captured =
      Repo.all(
        from c in "raw_captures",
          join: r in RequestRecord,
          on: c.gateway_request_id == r.id,
          where: like(r.session_id, ^(prefix <> "%")),
          order_by: r.session_id,
          select: r.session_id
      )

    assert captured == ["#{prefix}-after-1", "#{prefix}-after-2"]

    # And the chain is contiguous with correct back-links.
    [a, b, c] = recorded
    assert b.chain_seq == a.chain_seq + 1
    assert c.chain_seq == b.chain_seq + 1
    assert b.prev_row_hash == a.row_hash
    assert c.prev_row_hash == b.row_hash
  end

  test "an over-long session id reaches the ledger intact rather than failing the insert" do
    # The columns are `text` on purpose (migration 20260803051727): a
    # client-controlled value that overflowed a varchar turned into a
    # served-but-unrecorded request, which is a budget bypass.
    #
    # This asserts the *storage* half only. Bounding happens at the plug, and
    # is tested there — asserting `session_id != nil` here proved nothing,
    # since the query that found the row already required a matching prefix.
    prefix = "bounded-#{System.unique_integer([:positive])}"
    long_id = prefix <> String.duplicate("z", 4000)

    emit_and_sync(envelope(long_id))

    assert [row] = Repo.all(from r in RequestRecord, where: like(r.session_id, ^(prefix <> "%")))
    assert row.session_id == long_id
    assert byte_size(row.session_id) == byte_size(long_id)
  end
end
