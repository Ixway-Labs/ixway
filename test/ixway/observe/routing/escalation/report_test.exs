defmodule Ixway.Observe.Routing.Escalation.ReportTest do
  use Ixway.DataCase, async: true

  alias Ixway.Observe.RequestRecord
  alias Ixway.Observe.Routing.Escalation.{Consumption, Judgment, Report}

  test "empty observations still exhaust the database query budget" do
    now = DateTime.utc_now()
    sources = for _ <- 1..3, do: insert_request(Ecto.UUID.generate(), now, now)

    judgments =
      Enum.map(sources, fn source ->
        %Judgment{
          id: Ecto.UUID.generate(),
          request_id: source.id,
          session_id: source.session_id,
          intent: "ixway/query-budget",
          generation: "generation",
          source: "live",
          verdict: "escalate",
          judged_at: now
        }
      end)

    result = Consumption.run(judgments, sources, observation_query_budget: 1)
    assert result.observation_queries == 1
    assert result.observed_decision_references == 0
    assert result.counts == %{no_later_request: 1, report_observation_limit: 2}
  end

  test "quality never treats the judge's verdict as its own ground truth" do
    [a, b, c] = Enum.map(1..3, fn _ -> Ecto.UUID.generate() end)

    rows = [
      %{request_id: a, verdict: "adequate"},
      %{request_id: b, verdict: "unknown"},
      %{request_id: c, verdict: "escalate"}
    ]

    assert Map.take(Report.quality(rows, %{}), [
             :labeled,
             :agreed,
             :disagreed,
             :unknown,
             :unlabeled
           ]) == %{
             labeled: 0,
             agreed: 0,
             disagreed: 0,
             unknown: 0,
             unlabeled: 3
           }

    assert Map.take(Report.quality(rows, %{a => "adequate", b => "escalate", c => "adequate"}), [
             :labeled,
             :agreed,
             :disagreed,
             :unknown,
             :unlabeled
           ]) == %{
             labeled: 3,
             agreed: 1,
             disagreed: 2,
             unknown: 1,
             unlabeled: 0
           }
  end

  test "offline timing starts at answer completion and uses a strict before boundary" do
    completed = ~U[2026-09-09 12:00:00.000000Z]

    insert_offline_case(completed, 999, DateTime.add(completed, 1_000, :millisecond))
    insert_offline_case(completed, 1_000, DateTime.add(completed, 1_000, :millisecond))
    insert_offline_case(completed, 1_001, DateTime.add(completed, 1_000, :millisecond))
    insert_offline_case(nil, 10, DateTime.add(completed, 1_000, :millisecond))
    insert_offline_case(completed, nil, DateTime.add(completed, 1_000, :millisecond))

    assert Report.run("ixway/offline-timing", source: "offline").between_turns == %{
             ready_before_next: 1,
             next_arrived_first: 2,
             unmeasured: 2
           }
  end

  test "a pending claim has unknown cost and no judged timing" do
    completed = ~U[2026-09-09 12:00:00.000000Z]

    request =
      insert_request(Ecto.UUID.generate(), DateTime.add(completed, -1, :second), completed)

    Repo.insert!(%Judgment{
      request_id: request.id,
      session_id: request.session_id,
      intent: "ixway/pending-report",
      generation: "generation",
      source: "offline",
      verdict: "pending"
    })

    report = Report.run("ixway/pending-report", source: "offline")

    assert report.judge_cost == %{rows: 1, priced: 0, unpriced: 1, usd: nil}
    assert report.judge_latency_ms == %{measured: 0, p50: nil, p95: nil}
    assert report.between_turns == %{not_judged: 1}
  end

  test "retention orphans and bounded omissions stay in coverage, not a clean empty report" do
    ids = Enum.map(1..2, fn _ -> Ecto.UUID.generate() end)

    for id <- ids do
      Repo.insert!(%Judgment{
        request_id: id,
        session_id: "retained-latch",
        intent: "ixway/orphan",
        generation: "generation",
        source: "live",
        verdict: "escalate",
        judged_at: DateTime.utc_now()
      })
    end

    report = Report.run("ixway/orphan", source: "live", limit: 1, request_ids: ids)
    assert report.sampled == 1
    assert report.coverage.truncated
    assert length(report.coverage.source_requests_unavailable) == 1
    assert length(report.coverage.cohort_without_selected_judgment) == 1
    assert report.dispatch_consumption.counts == %{source_request_unavailable: 1}
    assert report.sessions == 0
  end

  test "bounded report checks label split leakage even outside its selected window" do
    now = ~U[2026-09-09 12:00:00.000000Z]
    request = insert_request("same-session", now, now)
    earlier = insert_request("same-session", DateTime.add(now, -60, :second), now)

    Repo.insert!(%Judgment{
      request_id: request.id,
      session_id: request.session_id,
      intent: "ixway/label-split",
      generation: "generation",
      source: "offline",
      verdict: "adequate"
    })

    entries =
      Enum.map([{request, "held_out"}, {earlier, "tuning"}], fn {source, split} ->
        %{
          "request_id" => source.id,
          "session_id" => source.session_id,
          "virtual_key_id" => source.virtual_key_id,
          "verdict" => "adequate",
          "split" => split,
          "adjudication" => "confirmed",
          "provenance" => %{
            "reviewer" => "reviewer",
            "evidence_ref" => "fixture",
            "independent" => true
          }
        }
      end)

    labels = %{
      "schema_version" => 1,
      "policy_generation" => "generation",
      "rubric_version" => "answer-quality@1",
      "labels" => entries
    }

    assert_raise ArgumentError, ~r/split leakage/, fn ->
      Report.run("ixway/label-split", limit: 1, labels: labels)
    end
  end

  defp insert_offline_case(completed_at, latency_ms, next_requested_at) do
    session_id = Ecto.UUID.generate()
    requested_at = DateTime.add(next_requested_at, -2, :second)
    request = insert_request(session_id, requested_at, completed_at)
    insert_request(session_id, next_requested_at, next_requested_at)

    Repo.insert!(%Judgment{
      request_id: request.id,
      session_id: session_id,
      intent: "ixway/offline-timing",
      generation: "generation",
      source: "offline",
      verdict: "adequate",
      latency_ms: latency_ms,
      judged_at: DateTime.add(next_requested_at, 1, :second)
    })
  end

  defp insert_request(session_id, requested_at, completed_at) do
    id = Ecto.UUID.generate()

    Repo.insert!(%RequestRecord{
      id: id,
      session_id: session_id,
      session_source: "client_header",
      status: "ok",
      http_status: 200,
      ingress_dialect: "anthropic",
      requested_at: requested_at,
      completed_at: completed_at,
      inserted_at: requested_at,
      idempotency_key: :crypto.hash(:sha256, id),
      chain_id: id,
      chain_seq: 1,
      row_hash: :crypto.hash(:sha256, id)
    })
  end
end
