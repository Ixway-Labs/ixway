defmodule Ixway.Routing.Intelligence.TaskIntentCampaignTest do
  @moduledoc """
  A System One campaign observing a Task intent profile (ADR-0287). The
  campaign keeps its own System One configuration and jobs; the profile's
  own `kind` judgments are scheduled beside them, and neither crashes the
  other. Campaigns are not extended to Task intent's own ranking.
  """

  use Ixway.DataCase, async: false
  import Ixway.SystemOneCampaignFixtures

  alias Ixway.Gateway.Routing.TaskIntent
  alias Ixway.Routing.Intelligence.{CampaignReport, Campaigns, Worker}

  @efficient %{backend: "fixture", model: "efficient"}
  @capable %{backend: "fixture", model: "capable"}

  test "an observed Task intent profile routes, observes and schedules both judgments" do
    tasks = [
      %{name: "ui", definition: "Front-end work.", targets: [@capable]},
      %{name: "subagent", targets: [@efficient]}
    ]

    ctx = setup_campaign(strategy: {TaskIntent, [tasks: tasks, judge: "judge"]})
    Campaigns.refresh()

    row = request(ctx, "observed")
    record = CampaignReport.record(row)
    assert record["replay"]["strategy"] == "system_one"
    assert row.routing_decision["strategy"]["replay"]["strategy"] == "task_intent"

    # One System One job for the campaign, one kind job for the profile.
    assert 2 == Worker.maybe_schedule(row)
    jobs = all_enqueued(worker: Worker)
    assert Enum.sort(Enum.map(jobs, & &1.args["strategy"])) == [nil, "task_intent"]

    system_one = Enum.find(jobs, &is_nil(&1.args["strategy"]))

    assert {:ok, [judgment]} =
             Worker.evaluate(row.id, ctx.intent.name,
               source: "live",
               generation: system_one.args["generation"]
             )

    assert judgment.campaign_id == ctx.campaign.id
    assert judgment.purpose == "answer"

    # The observer still routes the profile afterwards.
    assert {:ok, decision} = route(ctx, "observed")
    assert decision.feature_values.system_one_observer["replay"]
    assert decision.strategy.replay.strategy == "task_intent"
  end
end
