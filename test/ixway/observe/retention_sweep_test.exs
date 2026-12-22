defmodule Ixway.Observe.RetentionSweepTest do
  @moduledoc """
  Retention as enforced policy rather than an operator's good intentions.

  `Ixway.Observe.Retention` was implemented and tested from the start, and
  called by nothing — no scheduler, no mix task, despite its own docs claiming
  one. The capture design requires raw retention to be "per-key, time-boxed,
  and off by default"; `virtual_keys.raw_capture` is the per-key half and the
  time box simply did not exist, so a long-running deployment accumulated
  ~140 KB per request forever.

  The load-bearing property is the second test: purging bytes must not move a
  single derived number, because derivation runs at settlement and stores
  block identity as metadata. If that ever fails, retention has become
  destructive to billing rather than to privacy.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Observe
  alias Ixway.Observe.{Envelope, RawCapture, Retention, RetentionSweep}
  alias Ixway.Operator.SettingsCache

  @retention_settings ~w(retention.raw_capture_days retention.forget_content_days retention.ledger_days)

  setup do
    # Sandboxed settings roll back in SQL, while the node-local projection can
    # retain a preceding test's value and override these boot-config fixtures.
    Enum.each(@retention_settings, &SettingsCache.refresh/1)

    on_exit(fn ->
      Observe.sync()
      Enum.each(@retention_settings, &SettingsCache.refresh/1)
    end)

    :ok
  end

  defp emit(session_id, requested_at) do
    Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: requested_at,
      completed_at: DateTime.add(requested_at, 1, :second),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: session_id, agent_id: nil, parent: nil, source: "client_header"},
      request_body: ~s({"model":"m","messages":[{"role":"user","content":"retention probe"}]}),
      response_body: ~s({"usage":{"input_tokens":10,"output_tokens":5}}),
      requested_model: "retention-model",
      resolved_model: "retention-model",
      backend_id: "b",
      egress_path: :passthrough
    })

    Observe.sync()
  end

  defp seed_superseded_insight(at) do
    id = Ecto.UUID.bingenerate()

    Repo.insert_all("turn_insights", [
      %{
        id: id,
        digest_hash: :crypto.hash(:sha256, id),
        summary: "a label whose turns were re-derived away",
        activity: "implement",
        domain: "backend",
        keywords: [],
        model_id: "m",
        backend_id: "b",
        taxonomy_version: "1",
        inserted_at: at,
        updated_at: at
      }
    ])

    id
  end

  defp captures, do: Repo.aggregate(RawCapture, :count)
  defp requests, do: Repo.aggregate(from(r in "gateway_requests", select: r.id), :count)

  defp blocks(session_id) do
    Repo.one!(
      from b in "request_blocks",
        join: r in "gateway_requests",
        on: r.id == b.gateway_request_id,
        where: r.session_id == ^session_id,
        select: count(b.block_hash)
    )
  end

  describe "purge_raw_captures/1" do
    test "drops captures older than the window and keeps newer ones" do
      emit("old", ~U[2026-01-01 00:00:00.000000Z])
      emit("new", ~U[2026-08-04 00:00:00.000000Z])

      assert captures() == 2

      purged = Retention.purge_raw_captures(~U[2026-06-01 00:00:00.000000Z])

      assert purged == 1
      assert captures() == 1

      # And it is the right one that survived.
      assert Repo.one!(
               from c in RawCapture,
                 join: r in "gateway_requests",
                 on: r.id == c.gateway_request_id,
                 select: r.session_id
             ) == "new"
    end

    test "purging bytes moves no derived number" do
      emit("keeps-its-numbers", ~U[2026-01-01 00:00:00.000000Z])

      before_blocks = blocks("keeps-its-numbers")
      assert before_blocks > 0

      assert Retention.purge_raw_captures(~U[2026-06-01 00:00:00.000000Z]) == 1

      # The ledger row and every block position survive the payload.
      assert requests() == 1
      assert blocks("keeps-its-numbers") == before_blocks
    end

    test "scopes by the request's own time, not the capture's insert time" do
      # A re-ingested envelope writes a fresh capture row for old traffic. The
      # time box belongs to when the request happened, or re-ingesting would
      # silently resurrect data past its retention window.
      emit("old", ~U[2026-01-01 00:00:00.000000Z])

      assert Retention.purge_raw_captures(DateTime.utc_now()) == 1
    end
  end

  describe "the scheduled sweep" do
    test "a nil window sweeps nothing" do
      emit("ancient", ~U[2020-01-01 00:00:00.000000Z])
      assert captures() == 1

      original = Application.get_env(:ixway, Retention, [])
      on_exit(fn -> Application.put_env(:ixway, Retention, original) end)
      Application.put_env(:ixway, Retention, raw_capture_days: nil, forget_content_days: nil)

      assert :ok = perform_job(RetentionSweep, %{})

      # Nil means "do not sweep", never "sweep everything" — the direction a
      # misread config must fail in when the operation is a delete.
      assert captures() == 1
    end

    test "a configured window purges through the worker" do
      emit("ancient", ~U[2020-01-01 00:00:00.000000Z])

      original = Application.get_env(:ixway, Retention, [])
      on_exit(fn -> Application.put_env(:ixway, Retention, original) end)
      Application.put_env(:ixway, Retention, raw_capture_days: 30, forget_content_days: nil)

      assert :ok = perform_job(RetentionSweep, %{})

      assert captures() == 0
      assert requests() == 1
    end

    test "superseded labels ride the content window, gaining no knob of their own" do
      # ADR-0035: no new tier, no new policy vocabulary. A superseded label
      # inherits the retention of the content it describes, so a deployment
      # that keeps content forever keeps its labels forever — the answer it
      # already gave — and one that forgets content collects them with it.
      insight = seed_superseded_insight(~U[2020-01-01 00:00:00.000000Z])

      original = Application.get_env(:ixway, Retention, [])
      on_exit(fn -> Application.put_env(:ixway, Retention, original) end)

      Application.put_env(:ixway, Retention, raw_capture_days: nil, forget_content_days: nil)
      assert :ok = perform_job(RetentionSweep, %{})
      assert Repo.exists?(from ti in "turn_insights", where: ti.id == ^insight)

      Application.put_env(:ixway, Retention, raw_capture_days: nil, forget_content_days: 30)
      assert :ok = perform_job(RetentionSweep, %{})
      refute Repo.exists?(from ti in "turn_insights", where: ti.id == ^insight)
    end

    test "job args override config for a one-off run" do
      emit("recent", DateTime.utc_now())

      original = Application.get_env(:ixway, Retention, [])
      on_exit(fn -> Application.put_env(:ixway, Retention, original) end)
      Application.put_env(:ixway, Retention, raw_capture_days: nil, forget_content_days: nil)

      assert :ok = perform_job(RetentionSweep, %{"raw_capture_days" => 0})

      assert captures() == 0
    end
  end
end
