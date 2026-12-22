defmodule Ixway.Metrics.WorkTest do
  use ExUnit.Case, async: false
  alias Ixway.Metrics
  alias Ixway.Metrics.Work

  setup do
    Metrics.reset()
    Work.attach()
    :ok
  end

  defp series(name, labels),
    do: Enum.find(Metrics.snapshot(), &(&1.name == name and &1.labels == Enum.sort(labels)))

  defp native(ms), do: System.convert_time_unit(ms, :millisecond, :native)

  test "existing Ecto events retain query tails and distinguish missing queue timings" do
    :telemetry.execute(
      [:ixway, :repo, :query],
      %{query_time: native(80), total_time: native(90)},
      %{result: {:ok, :private}, query: "private SQL", params: ["private secret"]}
    )

    assert series("ixway_sql_queries_total", pool: "primary", outcome: "ok").value == 1
    assert %{count: 1, sum: sum} = series("ixway_sql_seconds", pool: "primary", stage: "query")
    assert_in_delta sum, 0.08, 0.000001
    refute series("ixway_sql_seconds", pool: "primary", stage: "queue")
    assert series("ixway_sql_seconds_missing_total", pool: "primary", stage: "queue").value == 1
    refute inspect(Metrics.snapshot()) =~ "private"
  end

  test "read pool failure and measured zero remain distinct from unknown timing" do
    :telemetry.execute(
      [:ixway, :query_repo, :query],
      %{queue_time: 0, query_time: -1, total_time: nil},
      %{result: {:error, :private}}
    )

    assert series("ixway_sql_queries_total", pool: "query", outcome: "error").value == 1
    assert %{count: 1, sum: sum} = series("ixway_sql_seconds", pool: "query", stage: "queue")
    assert sum == 0
    assert series("ixway_sql_seconds_missing_total", pool: "query", stage: "query").value == 1
    assert series("ixway_sql_seconds_missing_total", pool: "query", stage: "total").value == 1
  end

  test "Oban timings use native units and snoozes are not successful completion" do
    job = %Oban.Job{
      queue: "derive",
      worker: "Ixway.Observe.Derive",
      args: %{"secret" => "private"}
    }

    :telemetry.execute([:oban, :job, :stop], %{duration: native(70), queue_time: native(900)}, %{
      job: job,
      state: :snoozed,
      result: {:snooze, 5}
    })

    assert series("ixway_jobs_finished_total",
             queue: "derive",
             worker: "derive",
             outcome: "snoozed"
           ).value == 1

    assert %{count: 1, sum: sum} =
             series("ixway_job_seconds", queue: "derive", worker: "derive", stage: "run")

    assert_in_delta sum, 0.07, 0.000001
    refute inspect(Metrics.snapshot()) =~ "private"
  end

  test "unknown queues and workers collapse to finite labels and attach is idempotent" do
    Work.attach()

    for i <- 1..100 do
      :telemetry.execute([:oban, :job, :exception], %{duration: 0}, %{
        job: %Oban.Job{queue: "private-#{i}", worker: "Private.Worker#{i}"},
        state: :failure,
        reason: "private",
        stacktrace: ["private"]
      })
    end

    assert series("ixway_jobs_finished_total",
             queue: "other",
             worker: "other",
             outcome: "exception"
           ).value == 100

    assert series("ixway_job_seconds_missing_total",
             queue: "other",
             worker: "other",
             stage: "wait"
           ).value == 100

    refute inspect(Metrics.snapshot()) =~ "private"
  end

  test "known worker classes stay separate and unknown results are not successes" do
    for {worker, label} <- [
          {"Ixway.Observe.DeriveBatch", "derive_batch"},
          {"Ixway.Observe.TokenizeWorker", "tokenize"},
          {"Ixway.Observe.RepinWorker", "repin"}
        ] do
      :telemetry.execute([:oban, :job, :stop], %{}, %{
        job: %Oban.Job{queue: "derive", worker: worker},
        state: :future_state
      })

      assert series("ixway_jobs_finished_total",
               queue: "derive",
               worker: label,
               outcome: "unknown"
             ).value == 1
    end
  end
end
