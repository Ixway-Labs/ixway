defmodule Ixway.Capabilities.RefresherTest do
  @moduledoc """
  The quarter-hour reload reaches every node's score table, not only the
  table of the node that ran the cron job.

  Oban's cron inserts one job cluster-wide and one node runs it, so a worker
  that warmed its own ETS left every other node on its boot snapshot. The job
  now broadcasts, and each node's `Ixway.Capabilities.Refresher` reloads its
  own table from Postgres.

  `async: false` — the score table is node-global, and the refresher started
  here reaches the sandbox through shared mode.
  """

  use Ixway.DataCase, async: false

  alias Ixway.Capabilities
  alias Ixway.Capabilities.{Current, Refresher, RefreshWorker}
  alias Ixway.Gateway.CapabilityScores

  setup do
    CapabilityScores.reset()
    on_exit(&CapabilityScores.reset/0)
    :ok
  end

  test "the cron job signals every node rather than warming its own" do
    Phoenix.PubSub.subscribe(Ixway.PubSub, Capabilities.topic())

    assert :ok = perform_job(RefreshWorker, %{})

    assert_receive {Capabilities, :refresh}
    # Nothing was warmed in the job's own process: the table is reached only
    # through a node's refresher.
    assert CapabilityScores.all() == []
  end

  test "a node's refresher reloads its table when the job signals" do
    insert_current("model-a", 0.8)
    pid = start_supervised!({Refresher, name: :capability_refresher_test, events: true})

    assert :ok = perform_job(RefreshWorker, %{})
    _ = :sys.get_state(pid)

    assert {:ok, %{score: 0.8}} = CapabilityScores.lookup("model-a", "code_repair", "routine")
  end

  test "a refresher with events off ignores the signal" do
    insert_current("model-a", 0.8)
    pid = start_supervised!({Refresher, name: :capability_refresher_test, events: false})

    assert :ok = perform_job(RefreshWorker, %{})
    _ = :sys.get_state(pid)

    assert CapabilityScores.lookup("model-a", "code_repair", "routine") == :none
  end

  defp insert_current(model_ref, score) do
    now = DateTime.utc_now()

    Repo.insert!(%Current{
      model_ref: model_ref,
      task_class: "code_repair",
      complexity_level: "routine",
      score: score,
      n_sources: 1,
      sources: ["epoch_ai"],
      newest_observed_at: now,
      oldest_observed_at: now,
      confidence: "high",
      stratified: true
    })
  end
end
