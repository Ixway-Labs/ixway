defmodule Ixway.Routing.Intelligence.CampaignOperationsTest do
  use Ixway.DataCase, async: false
  import Ixway.SystemOneCampaignFixtures
  alias Ixway.Gateway.Routing.External
  alias Ixway.Gateway.Routing.External.Cache, as: ExternalCache
  alias Ixway.Gateway.Routing.SystemOne.Cache
  alias Ixway.Observe.{Envelope, RequestRecord}

  alias Ixway.Routing.Intelligence.{
    Admission,
    Archive,
    Campaign,
    CampaignReport,
    Campaigns,
    Config,
    EndpointProbe,
    Judgment,
    State,
    Worker
  }

  defmodule RevokingStub do
    def init(opts), do: opts

    def call(conn, opts) do
      opts[:revoke].()
      Ixway.SystemOneStub.call(conn, opts)
    end
  end

  test "the observer preserves a warm Switchyard advisory decision and its replay" do
    ctx = setup_campaign(strategy: {External, [route_id: "fixture", call: :advisory]})
    on_exit(fn -> ExternalCache.reset() end)

    ExternalCache.put(
      "switchyard",
      ctx.intent.name,
      %{backend: "fixture", model: "capable"},
      :advisory
    )

    assert {:ok, decision} = route(ctx, "switchyard")
    assert decision.selected.model == "capable"
    observation = decision.feature_values.system_one_observer
    assert observation["incumbent_strategy"].replay == decision.strategy.replay
    assert hd(observation["incumbent_ranked"]).model == "capable"
    assert Enum.sort(observation["candidate_ranked"]) == Enum.sort(decision.candidates)
    refute observation["applied"]
    assert {:ok, internal} = route(ctx, "routing-call", key_role: "routing")
    refute internal.feature_values.system_one_observer["eligible"]
    assert internal.feature_values.system_one_observer["replay"].fallback == "internal_request"
  end

  test "durable settlement schedules evaluation before derivation and repairs deduplicate" do
    ctx = setup_campaign()
    {:ok, decision} = route(ctx, "writer-schedule")
    now = DateTime.utc_now()

    Ixway.Observe.emit(%Envelope{
      ingress_dialect: :anthropic,
      method: "POST",
      path: "/v1/messages",
      requested_at: now,
      completed_at: DateTime.add(now, 1, :microsecond),
      status: :ok,
      http_status: 200,
      stream: false,
      session: %{id: "writer-schedule", agent_id: nil, parent: nil, source: "client_header"},
      key: ctx.key,
      request_body: Jason.encode!(body()),
      response_body:
        ~s({"content":[{"type":"text","text":"Five."}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":1}}),
      requested_model: ctx.intent.name,
      resolved_model: "efficient",
      backend_id: "fixture",
      egress_path: :passthrough,
      routing_decision: decision
    })

    Ixway.Observe.sync()
    row = Repo.one!(from r in RequestRecord, where: r.session_id == "writer-schedule")
    jobs = all_enqueued(worker: Worker, queue: :system_one)
    assert [%{args: %{"request_id" => id, "generation" => generation}}] = jobs
    assert id == row.id
    assert is_binary(generation)
    Worker.maybe_schedule(row)
    assert length(all_enqueued(worker: Worker)) == 1
    assert is_integer(get_in(row.routing_decision, ["feature_values", "routing_us"]))
  end

  test "paid endpoint probes require explicit opt-in and settle usage without publishing evidence" do
    setup_campaign()
    assert {:error, _} = EndpointProbe.run("judge")
    refute_receive {:system_one_call, _, _}
    assert {:ok, report} = EndpointProbe.run("judge", evaluate: true)
    assert report.contract_passed
    assert length(report.checks) == 2
    assert_receive {:system_one_call, _, _}
    assert_receive {:system_one_call, _, _}

    for check <- report.checks do
      row = Repo.get!(Judgment, check.judgment_id)
      assert row.source == "probe"
      ledger = Repo.get!(RequestRecord, check.ledger_request_id)
      assert ledger.request_class == "ixway_routing"
      refute ledger.unpriced

      refute get_in(ledger.routing_decision, ["feature_values", "system_one", "source_request_id"])
    end

    assert :ets.info(:ixway_system_one_evidence, :size) == 1
  end

  test "campaign withdrawal during accepted inference settles it and refuses the next paid call" do
    revoke = fn ->
      campaign =
        Repo.one!(
          from c in Campaign, where: c.intent == "ixway/campaign" and c.phase != "stopped"
        )

      {:ok, _} = Campaigns.transition(campaign.id, "stopped", campaign.revision, nil)
    end

    ctx =
      setup_campaign(
        campaign: %{"purpose" => "combined"},
        stub: RevokingStub,
        stub_options: [revoke: revoke]
      )

    row = request(ctx, "withdraw-between-calls")
    assert {:ok, [accepted, excluded]} = Worker.evaluate(row.id, ctx.intent.name)
    assert_receive {:system_one_call, _, _}
    refute_receive {:system_one_call, _, _}
    Ixway.Observe.sync()
    assert Repo.get!(RequestRecord, accepted.judge_request_id).cost_usd
    assert excluded.verdict == "excluded"
    assert excluded.reason == "inactive_or_changed_policy"
    assert excluded.attempted_at == nil
    assert excluded.judge_request_id == nil
  end

  test "archival preserves evidence and labels and prevents a delayed publication resurrecting it" do
    ctx = setup_campaign()
    row = request(ctx, "archive")
    generation = get_in(CampaignReport.record(row), ["replay", "feature_values", "generation"])

    {:ok, [judgment]} =
      Worker.evaluate(row.id, ctx.intent.name, source: "live", generation: generation)

    assert {:error, :stop_campaign_first} = Archive.campaign(ctx.campaign.id, nil)
    assert {:ok, _} = Campaigns.transition(ctx.campaign.id, "stopped", 1, nil)
    assert {:ok, 1} = Archive.campaign(ctx.campaign.id, nil)
    assert Repo.get!(Judgment, judgment.id).archived_at
    State.publish(judgment)

    State.repair(
      {~U[1970-01-01 00:00:00Z], "00000000-0000-0000-0000-000000000000"},
      "00000000-0000-0000-0000-000000000000"
    )

    assert :ets.info(:ixway_system_one_evidence, :size) == 1
    assert :ok = Cache.ready(Process.whereis(Cache))
    assert Enum.any?(Campaigns.events(ctx.campaign.id), &(&1.action == "archived"))
  end

  test "pending and unknown-cost effects retain concurrency and daily budget reservations" do
    ctx =
      setup_campaign(
        profile: %{
          "max_concurrent" => 1,
          "reservation_usd" => "0.01",
          "daily_budget_usd" => "0.01"
        }
      )

    assert {:error, :invalid_profile} =
             Config.profile(Map.put(ctx.profile, "reservation_usd", "0"))

    row = request(ctx, "reservation")
    {:ok, [original]} = Worker.evaluate(row.id, ctx.intent.name)

    original
    |> Ecto.Changeset.change(verdict: "pending", reserved_usd: Decimal.new("0.01"))
    |> Repo.update!()

    another = request(ctx, "blocked")
    assert {:ok, [excluded]} = Worker.evaluate(another.id, ctx.intent.name)
    assert excluded.reason == "concurrency_limit"
    assert Admission.health("judge").pending == 1
    original |> Ecto.Changeset.change(verdict: "error") |> Repo.update!()
    third = request(ctx, "budget")
    assert {:ok, [excluded]} = Worker.evaluate(third.id, ctx.intent.name)
    assert excluded.reason == "judge_budget"
    refute excluded.attempted_at
  end

  test "continued sessions and missing prefixes invalidate previously recorded completion" do
    ctx = setup_campaign()
    row = request(ctx, "continued")
    outcome(ctx, row)
    assert CampaignReport.run(ctx.campaign).arms["shadow"].successes == 1
    request(ctx, "continued", %{requested_at: DateTime.add(DateTime.utc_now(), 1)})
    assert CampaignReport.run(ctx.campaign).arms["shadow"].incomplete_units == 1
    old = DateTime.add(DateTime.utc_now(), -86_401)
    request(ctx, "prefix", %{requested_at: old, completed_at: old})
    terminal = request(ctx, "prefix")
    outcome(ctx, terminal)
    report = CampaignReport.run(ctx.campaign)
    assert report.arms["shadow"].incomplete_units == 2
    assert report.arms["shadow"].successes == 0
  end

  test "sessions spanning phases and missing observer records cannot qualify economics" do
    ctx = setup_campaign()
    request(ctx, "cross-phase")
    ctx.campaign |> Ecto.Changeset.change(phase: "canary") |> Repo.update!()
    Campaigns.refresh()
    row = request(ctx, "cross-phase", %{requested_at: DateTime.utc_now()})
    outcome(ctx, row)
    arm = CampaignReport.record(row)["arm"]
    report = CampaignReport.run(ctx.campaign)
    assert report.arms[arm].incomplete_units == 1
    assert report.arms[arm].successes == 0
    row = request(ctx, "missing", %{requested_at: DateTime.utc_now()})

    decision =
      update_in(row.routing_decision, ["feature_values"], &Map.delete(&1, "system_one_observer"))

    row |> Ecto.Changeset.change(routing_decision: decision) |> Repo.update!()
    report = CampaignReport.run(ctx.campaign)
    assert report.unobserved_requests == 1
    refute report.promotion.checks["observer_coverage"]
  end

  test "a complete priced trial can promote, and measured cost regression triggers rollback" do
    ctx = setup_campaign(campaign: %{"min_units" => 10, "max_quality_loss" => 0.2})
    campaign = ctx.campaign |> Ecto.Changeset.change(phase: "canary") |> Repo.update!()
    Campaigns.refresh()

    for n <- 1..100 do
      row = request(ctx, "trial#{n}")

      if CampaignReport.record(row)["arm"] == "treatment",
        do: row |> Ecto.Changeset.change(cost_usd: Decimal.new("0.01")) |> Repo.update!()

      outcome(ctx, row)
    end

    report = CampaignReport.run(campaign)
    assert report.promotion.allowed
    assert report.arms["treatment"].time_to_success_ms.count > 0
    assert {:ok, active} = Campaigns.transition(campaign.id, "active", 1, nil)

    Repo.update_all(
      from(r in RequestRecord,
        where:
          fragment("?->'feature_values'->'system_one_observer'->>'arm'", r.routing_decision) ==
            "treatment"
      ),
      set: [cost_usd: Decimal.new("1.00")]
    )

    assert CampaignReport.run(active).guardrail_stop == "cost_per_success"
    Campaigns.monitor()
    assert Repo.get!(Campaign, campaign.id).phase == "stopped"
  end

  @tag :jev_live
  @tag timeout: 90_000
  test "authorized live endpoint probes exercise the pinned ReqLLM contract and ledger" do
    assert is_binary(System.get_env("JEV_API_KEY"))

    setup_campaign(
      profile: %{
        "provider" => "typesafe",
        "base_url" => "https://api.typesafe.ai",
        "credential" => %{"env" => "JEV_API_KEY"},
        "model" => "jev-1.13.0",
        "residency" => "cloud",
        "timeout_ms" => 15_000
      }
    )

    assert {:ok, report} = EndpointProbe.run("judge", evaluate: true)
    assert report.contract_passed
    assert Enum.all?(report.checks, &(&1.actual_model == "jev-1.13.0"))
    IO.puts("Endpoint contract evidence: " <> Jason.encode!(report))
  end

  defp outcome(ctx, row),
    do:
      CampaignReport.record_outcome(
        %{
          "campaign_id" => ctx.campaign.id,
          "request_id" => row.id,
          "outcome" => "success",
          "source" => "deterministic",
          "evidence_ref" => "fixture-verifier"
        },
        nil
      )
end
