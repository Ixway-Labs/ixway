defmodule Ixway.Demo.AnalyticsTest do
  use Ixway.DataCase, async: false
  alias Ixway.Demo.{Analytics, Catalog, Personas, Replay, Safety}
  alias Ixway.Efficiency.{Scan, Worker}
  alias Ixway.Execution.Project

  setup do
    Ixway.DemoRuntime.setup()

    path =
      Path.join(System.tmp_dir!(), "ixway-analytics-#{System.unique_integer([:positive])}.json")

    previous = Application.get_env(:ixway, :demo_credentials_path)
    Application.put_env(:ixway, :demo_credentials_path, path)

    on_exit(fn ->
      File.rm(path)

      if previous,
        do: Application.put_env(:ixway, :demo_credentials_path, previous),
        else: Application.delete_env(:ixway, :demo_credentials_path)
    end)

    :ok
  end

  test "real queued scans find the long original anchor while the nearby negative stays below default occurrences" do
    {:ok, context} = context("positive")

    selected =
      Catalog.sessions(anchor: context.anchored_at, cycles: 1)
      |> Enum.filter(&(&1.employee_id == "e28"))
      |> Enum.map(& &1.id)

    assert {:ok, replay} = Replay.run(context, session_ids: selected)
    assert {:ok, report} = Analytics.run(context, replay)
    assert report.status == "complete"
    assert report.thresholds["min_result_bytes"] == 16_384
    assert report.thresholds["min_input_requests"] == 4
    assert report.positive_sessions == 1
    assert report.positive_sessions_with_findings == 1
    assert report.negative_sessions == 1
    assert report.negative_sessions_with_findings == 0
    assert report.findings > 0
    count = Repo.aggregate(Scan, :count)
    assert {:ok, repeated} = Analytics.run(context, replay)
    assert repeated.scan_id == report.scan_id
    assert Repo.aggregate(Scan, :count) == count
  end

  test "foreign pending and executing jobs refuse before creating scans" do
    {:ok, context} = context("foreign")
    assert {:ok, replay} = Replay.run(context, session_limit: 1)

    foreign =
      %{"scan_id" => Ecto.UUID.generate(), "page_revision" => 0}
      |> Worker.new()
      |> Oban.insert!()

    assert {:error, :foreign_or_executing_efficiency_jobs} = Analytics.run(context, replay)
    assert Repo.aggregate(Scan, :count) == 0
    Oban.cancel_job(foreign.id)

    assert {:ok, job} =
             Personas.with_session(context, :owner, fn caller ->
               Ixway.Efficiency.enqueue(caller, Project.default_id(),
                 since: DateTime.add(context.anchored_at, -14, :day),
                 until: context.anchored_at
               )
             end)

    job |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
    assert {:error, :foreign_or_executing_efficiency_jobs} = Analytics.run(context, replay)
    assert Repo.aggregate(Scan, :count) == 1
    assert Repo.get!(Scan, job.args["scan_id"]).status == "pending"
  end

  test "expired manual authority is blocked normally before a fresh bounded scan" do
    {:ok, context} = context("resume")
    assert {:ok, replay} = Replay.run(context, session_limit: 1)

    assert {:ok, job} =
             Personas.with_session(context, :owner, fn caller ->
               Ixway.Efficiency.enqueue(caller, Project.default_id(),
                 since: DateTime.add(context.anchored_at, -14, :day),
                 until: context.anchored_at
               )
             end)

    assert {:ok, report} = Analytics.run(context, replay)
    refute report.scan_id == job.args["scan_id"]
    stale = Repo.get!(Scan, job.args["scan_id"])
    assert stale.status == "blocked"
    assert stale.last_error == "forbidden"
    assert Repo.get!(Oban.Job, job.id).state == "cancelled"
    assert report.status == "complete"
    assert {:ok, repeated} = Analytics.run(context, replay)
    assert repeated.scan_id == report.scan_id
  end

  test "invalid bounds and foreign replay refuse" do
    assert {:error, :invalid_analytics_options} = Analytics.run(%{}, %{}, max_pages: 0)
    {:ok, context} = context("source")
    assert {:error, :foreign_analytics_source} = Analytics.run(context, %{})
  end

  defp context(suffix) do
    Safety.authorize_seed(
      dataset_id: "ixway-demo-v2-analytics-" <> suffix,
      anchored_at: DateTime.utc_now() |> DateTime.truncate(:second),
      specification: %{
        "days" => 14,
        "cycles" => 1,
        "profile" => "showcase",
        "extraction" => "fixture-v2"
      }
    )
  end
end
