defmodule Ixway.Routing.Intelligence.CampaignsTest do
  use Ixway.DataCase, async: false
  import Ixway.SystemOneCampaignFixtures
  alias Ixway.Gateway.Routing.SystemOne.{CampaignCache, Observer}
  alias Ixway.Operator.Settings

  alias Ixway.Routing.Intelligence.{
    CampaignReport,
    Campaigns,
    Config,
    Judgment,
    Qualification,
    Worker
  }

  test "shadow observes without changing dispatch, then a qualified treatment consumes the same evidence" do
    ctx = setup_campaign()

    session =
      Enum.find(
        1..100,
        &(Observer.assign(ctx.campaign.id, ctx.key.id, "s#{&1}", 0.5) == "treatment")
      )
      |> then(&"s#{&1}")

    row = request(ctx, session)
    generation = get_in(CampaignReport.record(row), ["replay", "feature_values", "generation"])

    assert {:ok, [judgment]} =
             Worker.evaluate(row.id, ctx.intent.name, source: "live", generation: generation)

    assert judgment.verdict == "escalate"
    assert judgment.campaign_id == ctx.campaign.id
    assert {:ok, shadow} = route(ctx, session)
    assert shadow.selected.model == "efficient"
    assert hd(shadow.feature_values.system_one_observer["candidate_ranked"]).model == "capable"
    refute shadow.feature_values.system_one_observer["applied"]

    assert {:error, {:qualification_required, _}} =
             Campaigns.transition(ctx.campaign.id, "canary", 1, nil)

    # The gate itself is tested with independent labels below; this fixture
    # changes only the persisted state to exercise the request-path arm.
    canary = ctx.campaign |> Ecto.Changeset.change(phase: "canary") |> Repo.update!()
    Campaigns.refresh()
    assert {:ok, treatment} = route(ctx, session)
    assert treatment.selected.model == "capable"
    assert treatment.feature_values.system_one_observer["dispatch_changed"]
    assert judgment.id in treatment.feature_values.system_one_observer["evidence_ids"]

    control =
      Enum.find(1..100, &(Observer.assign(canary.id, ctx.key.id, "c#{&1}", 0.5) == "control"))
      |> then(&"c#{&1}")

    assert {:ok, decision} = route(ctx, control)
    assert decision.selected.model == "efficient"
    assert decision.feature_values.system_one_observer["arm"] == "control"
    assert {:ok, _} = Campaigns.transition(canary.id, "stopped", 1, nil, "operator_stop")
    assert :none = CampaignCache.lookup(ctx.intent.name)
    assert {:ok, stopped} = route(ctx, session)
    assert stopped.selected.model == "efficient"
    refute stopped.feature_values[:system_one_observer]
  end

  test "cold observer preserves incumbent, affinity wins, drift withdraws the observer" do
    ctx = setup_campaign(pin: true)
    row = request(ctx, "pinned")
    generation = get_in(CampaignReport.record(row), ["replay", "feature_values", "generation"])

    assert {:ok, [_]} =
             Worker.evaluate(row.id, ctx.intent.name, source: "live", generation: generation)

    ctx.campaign
    |> Ecto.Changeset.change(
      phase: "canary",
      config: Map.put(ctx.campaign.config, "fraction", 1.0)
    )
    |> Repo.update!()

    Campaigns.refresh()
    assert {:ok, pinned} = route(ctx, "pinned")
    assert pinned.selected.model == "efficient"
    refute pinned.feature_values.system_one_observer["dispatch_changed"]
    assert pinned.feature_values.system_one_observer["override"] == "session_pin"

    {:ok, _} =
      Settings.put(Config.setting(), %{
        "judge" => %{ctx.profile | "epoch" => "changed"}
      })

    assert {:ok, changed} = route(ctx, "pinned")
    refute changed.feature_values[:system_one_observer]

    assert {:error, :inactive_or_changed_policy} =
             Worker.evaluate(row.id, ctx.intent.name, source: "live", generation: generation)
  end

  test "held-out qualification requires independent labels for the frozen revision" do
    ctx = setup_campaign(campaign: %{"min_labels" => 10})

    # The fixture key is randomized, so a small batch can yield too few test sessions.
    sessions =
      1..1024
      |> Stream.map(&"label#{&1}")
      |> Stream.filter(&(Qualification.split(ctx.key.id, &1) == "test"))
      |> Enum.take(10)

    rows =
      for session <- sessions do
        row = request(ctx, session)
        {:ok, [judge]} = Worker.evaluate(row.id, ctx.intent.name)
        judge
      end

    assert length(rows) == 10
    assert {:ok, dataset} = Qualification.create("held-out", Enum.map(rows, & &1.id), nil)

    for row <- rows do
      assert {:ok, _} =
               Qualification.label(
                 %{
                   "dataset_id" => dataset.id,
                   "judgment_id" => row.id,
                   "question" => "adequacy.escalate",
                   "value" => 1,
                   "source" => "deterministic",
                   "rubric" => "routing-judgment@1",
                   "evidence_ref" => "fixture-verifier"
                 },
                 nil
               )
    end

    assert Qualification.for_campaign(ctx.campaign).qualified
    assert {:ok, canary} = Campaigns.transition(ctx.campaign.id, "canary", 1, nil)
    assert canary.revision == 2
    assert {:error, {:evidence_required, _}} = Campaigns.transition(canary.id, "active", 2, nil)
    assert {:error, :changed} = Campaigns.transition(canary.id, "stopped", 1, nil)
    assert length(Campaigns.events(canary.id)) == 2
    assert {:ok, exported} = Qualification.export(dataset.id)
    assert exported.format == "ixway.system_one.dataset@1"
    assert length(exported.labels) == 10

    assert {:ok, duplicate} =
             Qualification.create("duplicate membership", Enum.map(rows, & &1.id), nil)

    first = hd(rows)

    assert {:ok, _} =
             Qualification.label(
               %{
                 "dataset_id" => duplicate.id,
                 "judgment_id" => first.id,
                 "question" => "adequacy.escalate",
                 "value" => 0,
                 "source" => "human",
                 "rubric" => "routing-judgment@1",
                 "evidence_ref" => "conflicting-review"
               },
               nil
             )

    refute Qualification.for_campaign(ctx.campaign).qualified
    assert Qualification.for_campaign(ctx.campaign).conflicts == 1
  end

  test "missing costs, conflicting outcomes and partial cohorts cannot authorize promotion" do
    ctx = setup_campaign()
    row = request(ctx, "outcome", %{unpriced: true, cost_usd: nil})

    params = %{
      "campaign_id" => ctx.campaign.id,
      "request_id" => row.id,
      "outcome" => "success",
      "source" => "human",
      "evidence_ref" => "review/1"
    }

    assert {:ok, _} = CampaignReport.record_outcome(params, nil)
    report = CampaignReport.run(ctx.campaign)
    assert report.arms["shadow"].successes == 1
    assert report.arms["shadow"].cost_per_success == nil
    refute report.promotion.allowed
    assert {:ok, _} = CampaignReport.record_outcome(%{params | "outcome" => "failure"}, nil)
    report = CampaignReport.run(ctx.campaign)
    assert report.arms["shadow"].conflicts == 1
    assert report.arms["shadow"].successes == 0

    assert {:error, :invalid_outcome} =
             CampaignReport.record_outcome(%{params | "request_id" => Ecto.UUID.generate()}, nil)
  end

  test "evaluation admission records expiry, sampling and reservations without invisible calls" do
    ctx = setup_campaign(profile: %{"max_queue_age_ms" => 1000, "calls_per_minute" => 1})
    old = request(ctx, "old", %{completed_at: DateTime.add(DateTime.utc_now(), -10)})
    generation = get_in(CampaignReport.record(old), ["replay", "feature_values", "generation"])

    assert {:ok, [excluded]} =
             Worker.evaluate(old.id, ctx.intent.name, source: "live", generation: generation)

    assert excluded.reason == "expired_work"
    refute excluded.judge_request_id
    row = request(ctx, "fresh")
    assert {:ok, [first]} = Worker.evaluate(row.id, ctx.intent.name)
    assert first.attempted_at
    second = request(ctx, "another")
    assert {:ok, [limited]} = Worker.evaluate(second.id, ctx.intent.name)
    assert limited.reason == "rate_limit"
    refute limited.judge_request_id
    assert Repo.aggregate(from(j in Judgment, where: not is_nil(j.attempted_at)), :count) == 1
  end
end
