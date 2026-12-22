defmodule Ixway.Observe.RetentionCaptureChunksTest do
  @moduledoc """
  Capture chunks are collected by date, without a reference scan (ADR-0144).

  A chunk is dated the day of the latest capture that referenced it, so one
  dated before the oldest remaining capture was written cannot be named by
  any capture left — whichever path deleted the ones that named it.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, Envelope, Retention}

  @session "cc-2.1.332-subagent-compaction"

  setup do
    on_exit(&Observe.sync/0)
    gateway = Application.get_env(:ixway, Ixway.Gateway, [])
    on_exit(fn -> Application.put_env(:ixway, Ixway.Gateway, gateway) end)
    Application.put_env(:ixway, Ixway.Gateway, Keyword.put(gateway, :raw_capture, true))
    :ok
  end

  test "chunks dated before the oldest capture go; the ones a capture names stay" do
    kept_body = body(10)
    emit("chunks-kept", kept_body)

    ten_days_ago = Date.add(Date.utc_today(), -10)

    capture =
      Repo.one!(from c in "raw_captures", select: map(c, [:request_chunks, :request_sha256]))

    named = capture.request_chunks

    # The capture was written ten days ago, and so were the chunks it names.
    Repo.update_all("raw_captures",
      set: [inserted_at: DateTime.new!(ten_days_ago, ~T[12:00:00], "Etc/UTC")]
    )

    Repo.update_all(from(k in "capture_chunks", where: k.hash in ^named),
      set: [last_referenced_on: ten_days_ago]
    )

    # A body whose captures are gone: its chunks were last named forty days
    # ago, before anything still stored.
    orphans = CaptureBody.chunks(body(3))
    {:ok, _written} = CaptureBody.put_chunks(orphans, Date.add(Date.utc_today(), -40))
    orphan_hashes = orphans |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 in named))

    assert Retention.sweep_capture_chunks() == length(Enum.uniq(orphan_hashes))

    assert Repo.aggregate(from(k in "capture_chunks", where: k.hash in ^orphan_hashes), :count) ==
             0

    assert CaptureBody.request_body(Map.put(capture, :request_body, nil)) == kept_body
  end

  test "a capture that no longer reassembles is an audit finding" do
    emit("chunks-audited", body(10))
    assert audit_findings() == []

    [hash | _rest] = Repo.one!(from c in "raw_captures", select: c.request_chunks)
    Repo.delete_all(from k in "capture_chunks", where: k.hash == ^hash)

    ExUnit.CaptureLog.capture_log(fn ->
      assert [finding] = audit_findings()
      assert finding =~ "does not reassemble"
    end)
  end

  defp audit_findings do
    result = Ixway.Audit.run(nil, only: ["capture-chunk-integrity"], fingerprint: "chunks")
    Enum.find(result.checks, &(&1.id == "capture-chunk-integrity")).findings
  end

  test "with no capture left, only chunks referenced today stay" do
    {:ok, _written} =
      CaptureBody.put_chunks(CaptureBody.chunks(body(3)), Date.add(Date.utc_today(), -1))

    today = CaptureBody.chunks(body(10))
    {:ok, _written} = CaptureBody.put_chunks(today, Date.utc_today())

    Retention.sweep_capture_chunks()

    assert Repo.all(from k in "capture_chunks", select: k.last_referenced_on) |> Enum.uniq() ==
             [Date.utc_today()]
  end

  defp body(seq),
    do: @session |> Ixway.SessionFixture.exchange(seq) |> Map.fetch!(:request) |> Jason.encode!()

  defp emit(session_id, body) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: DateTime.utc_now(),
      completed_at: DateTime.utc_now(),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: body,
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "chunk-sweep-model",
      resolved_model: "chunk-sweep-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end
end
