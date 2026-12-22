defmodule Ixway.Demo.ExtractionTest do
  use Ixway.DataCase, async: false
  alias Ixway.Demo.{Catalog, Extraction, Replay, Safety}
  alias Ixway.DemoRuntime
  alias Ixway.Observe.Extract

  alias Ixway.Observe.Extract.{
    CallInsight,
    LabeledCall,
    LabeledSession,
    LabeledTurn,
    SessionInsight,
    TurnInsight,
    Worker,
    WorkProduct
  }

  alias Ixway.Observe.Extract.Backend.OpenAI
  alias Ixway.Observe.{RequestRecord, Session}

  setup do
    DemoRuntime.setup()
    :ok
  end

  test "bounded replay labels through workers and resumes without duplicate insights" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-test",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    assert {:ok, replay} = Replay.run(context, session_limit: 1)
    assert {:error, :extraction_job_limit} = Extraction.run(context, replay, max_jobs: 1)
    assert {:ok, report} = Extraction.run(context, replay)
    assert report.eligible.turns > 0
    assert report.eligible.calls > 0
    assert report.eligible.sessions == 1
    assert report.failed == 0
    assert report.provider_calls == 0
    assert Repo.aggregate(LabeledTurn, :count) == report.eligible.turns
    assert Repo.aggregate(LabeledSession, :count) == 1

    assert Repo.exists?(
             from p in WorkProduct,
               where: not is_nil(p.output_id) and p.source == "deterministic"
           )

    assert Enum.all?(Repo.all(TurnInsight), &(&1.backend_id == "demo-fixture"))

    assert Enum.all?(
             Repo.all(SessionInsight),
             &(&1.backend_id == "demo-fixture" and &1.outcome != "delivered")
           )

    before = {Repo.aggregate(TurnInsight, :count), Repo.aggregate(SessionInsight, :count)}
    assert {:ok, resumed} = Extraction.run(context, replay)
    assert resumed.eligible == report.eligible
    assert before == {Repo.aggregate(TurnInsight, :count), Repo.aggregate(SessionInsight, :count)}
    assert Extract.configured_backend() == :off
  end

  test "repeated authored calls across cycles share one label identity" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-cycles",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    catalog = Catalog.sessions(anchor: context.anchored_at)
    first = hd(catalog)
    second = Enum.find(catalog, &(&1.scenario_id == first.scenario_id and &1.id != first.id))
    assert {:ok, replay} = Replay.run(context, session_ids: [first.id, second.id])
    assert {:ok, report} = Extraction.run(context, replay)
    assert report.eligible.sessions == 2

    assert Repo.aggregate(LabeledCall, :count) >
             Repo.aggregate(CallInsight, :count)
  end

  test "a later-cycle scripted error retains its own catalog session identity" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-error-cycle",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    catalog = Catalog.sessions(anchor: context.anchored_at)
    failed = Enum.find(catalog, &(&1.employee_id == "e04" and &1.outcome == :error))
    earlier = Enum.find(catalog, &(&1.scenario_id == failed.scenario_id and &1.id != failed.id))
    assert {:ok, replay} = Replay.run(context, session_ids: [earlier.id, failed.id])

    assert Repo.all(
             from r in RequestRecord,
               join: session in Session,
               on: session.id == r.derived_session_id,
               where: r.session_id != session.asserted_key,
               select: r.id
           ) == []

    assert {:ok, report} = Extraction.run(context, replay)
    assert report.eligible.sessions == 2
  end

  test "identical bounded final-check digests ignore catalog cycle metadata" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-bounded-digest",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    stories =
      Catalog.sessions(anchor: context.anchored_at)
      |> Enum.filter(
        &(&1.employee_id == "e28" and
            String.starts_with?(&1.title, "Review AI workflow inventory"))
      )

    assert length(stories) == 2
    assert {:ok, replay} = Replay.run(context, session_ids: Enum.map(stories, & &1.id))
    assert {:ok, report} = Extraction.run(context, replay)
    assert report.eligible.sessions == 2
    assert Repo.aggregate(LabeledTurn, :count) > Repo.aggregate(TurnInsight, :count)
    assert {:ok, again} = Extraction.run(context, replay)
    assert again.eligible == report.eligible
  end

  test "a recent owned session refuses before any label job is created" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-unsettled",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    assert {:ok, replay} = Replay.run(context, session_limit: 1)
    session = Repo.one!(Session)

    Repo.update_all(from(s in Session, where: s.id == ^session.id),
      set: [last_seen_at: DateTime.utc_now()]
    )

    assert Repo.aggregate(from(j in Oban.Job, where: j.queue == "extract"), :count) == 0
    assert {:error, {:unsettled_fixture_sessions, [id]}} = Extraction.run(context, replay)
    assert id == session.id
    assert Repo.aggregate(from(j in Oban.Job, where: j.queue == "extract"), :count) == 0
    assert Repo.aggregate(TurnInsight, :count) == 0
    assert Repo.aggregate(SessionInsight, :count) == 0
  end

  test "foreign pending jobs refuse before creating labels" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-foreign",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    assert {:ok, replay} = Replay.run(context, session_limit: 1)
    %{turn_id: Ecto.UUID.generate()} |> Worker.new() |> Oban.insert!()
    assert {:error, :foreign_extract_jobs} = Extraction.run(context, replay)
    assert Repo.aggregate(TurnInsight, :count) == 0
  end

  test "configured nonfixture backend is refused and retained" do
    {:ok, context} =
      Safety.authorize_seed(
        dataset_id: "ixway-demo-extraction-config",
        anchored_at: ~U[2026-10-19 00:00:00Z],
        specification: %{"days" => 14, "cycles" => 2, "extraction" => "fixture-v2"}
      )

    assert {:ok, replay} = Replay.run(context, session_limit: 1)

    Application.put_env(:ixway, Ixway.Observe.Extract, backend: OpenAI)

    assert {:error, _} = Extraction.run(context, replay)

    assert Application.get_env(:ixway, Ixway.Observe.Extract) ==
             [backend: OpenAI]

    assert Repo.aggregate(TurnInsight, :count) == 0
  end

  test "unowned extraction and invalid bounds refuse" do
    assert {:error, :invalid_extraction_options} = Extraction.run(%{}, %{}, max_jobs: 0)
    assert {:error, _} = Extraction.run(%{}, %{})
  end
end
