defmodule Ixway.Demo.Observed.HostTest do
  use ExUnit.Case, async: false
  alias Ixway.Demo.Observed.{Artifacts, Contracts, Environment, Host, Journal}
  alias Lemieux.Providers.Scripted
  @sources Path.expand("../../../../priv/demo/observed", __DIR__)
  @runtime Ixway.Demo.Observed.HostTest.Runtime

  setup do
    root = Path.join(System.tmp_dir!(), "observed-host-#{Ecto.UUID.generate()}")
    on_exit(fn -> File.rm_rf!(root) end)
    start_supervised!({Lemieux.Supervisor, name: @runtime})
    journal = start_supervised!({Journal, root: Path.join(root, "private/journal")})
    {:ok, bundle} = Contracts.load(@sources)

    opts = [
      journal: journal,
      private_root: Path.join(root, "private"),
      workspace_root: Path.join(root, "actors"),
      bundle: bundle,
      model: "offline-test",
      profile: "offline_rehearsal",
      supervisor: @runtime
    ]

    %{root: root, journal: journal, opts: opts}
  end

  defp host(opts) do
    start_supervised!(Supervisor.child_spec({Host, opts}, id: make_ref(), restart: :temporary))
  end

  # Independently reviewed prerequisite artifacts isolate lifecycle assertions
  # from provider behavior. Actual native file tools produce the tested jobs.
  defp published_fixture(context, job_id, candidate \\ %{}) do
    job = Enum.find(context.opts[:bundle].jobs, &(&1["id"] == job_id))
    id = Ecto.UUID.generate()
    workspace = Path.join(context.root, "reviewed-fixture-#{id}")

    for path <- job["deliverables"] do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))

      File.write!(
        Path.join(workspace, path),
        Map.get(candidate, path, "Reviewed #{job_id} prerequisite #{path}")
      )
    end

    attempt = %{
      "id" => id,
      "sequence" => map_size(Map.get(Journal.snapshot(context.journal), "attempts", %{})) + 1,
      "job_id" => job_id,
      "actor_id" => job["actor_id"],
      "lifecycle" => "submitted",
      "status" => "completed",
      "input_refs" => fixture_refs(context, job),
      "input_artifacts" => [],
      "candidate_sha256" => fixture_candidate(context),
      "source_sha256" => context.opts[:bundle].world_sha256
    }

    :ok =
      Journal.transaction(context.journal, fn data ->
        {:ok, :ok, Map.update(data, "attempts", %{id => attempt}, &Map.put(&1, id, attempt))}
      end)

    {:ok, _} =
      Artifacts.submit(
        context.journal,
        Path.join(context.root, "private"),
        attempt,
        workspace,
        job["deliverables"]
      )

    :ok =
      Artifacts.review(context.journal, id, "verified", %{
        "reviewer" => "independent prerequisite fixture",
        "candidate_verdict" => "passed"
      })

    attempt
  end

  defp fixture_refs(context, job) do
    jobs = context.opts[:bundle].jobs
    ancestors = fixture_ancestors(jobs, job["prerequisites"], MapSet.new())

    records =
      Artifacts.published(context.journal)
      |> Enum.filter(&MapSet.member?(ancestors, &1["job_id"]))

    latest = Map.new(records, &{&1["job_id"], &1["attempt_id"]})

    records
    |> Enum.filter(&(&1["attempt_id"] == latest[&1["job_id"]]))
    |> Enum.map(&Map.take(&1, ["attempt_id", "job_id", "path", "sha256"]))
  end

  defp fixture_ancestors(_jobs, [], seen), do: seen

  defp fixture_ancestors(jobs, [id | rest], seen) do
    if MapSet.member?(seen, id),
      do: fixture_ancestors(jobs, rest, seen),
      else:
        fixture_ancestors(
          jobs,
          rest ++ Enum.find(jobs, &(&1["id"] == id))["prerequisites"],
          MapSet.put(seen, id)
        )
  end

  defp fixture_candidate(context) do
    Artifacts.published(context.journal)
    |> Enum.filter(&(&1["path"] == "outputs/candidate/api.py"))
    |> List.last()
    |> Access.get("candidate_sha256")
  end

  defp writing_script(files) do
    Enum.map(files, fn {path, bytes} ->
      Scripted.tool_call(Ecto.UUID.generate(), "write", %{"path" => path, "content" => bytes})
    end) ++
      [Scripted.complete("Submitted actual local files.")]
  end

  test "generation cannot bypass unqualified route admission", %{opts: opts, journal: journal} do
    options = Keyword.put(opts, :profile, "generation")
    assert {:error, _} = start_supervised(Supervisor.child_spec({Host, options}, id: make_ref()))
    refute Journal.snapshot(journal)["host_manifest"]
  end

  test "reconciling an unknown attempt refuses without killing the journal", context do
    host = host(Keyword.put(context.opts, :provider_factory, fn _ -> Scripted.new([]) end))

    assert {:error, :invalid_reconciliation} =
             Host.reconcile(host, Ecto.UUID.generate(), %{
               "action" => "abandon",
               "reason" => "unknown"
             })

    assert Process.alive?(context.journal)
  end

  test "implementation binding survives a full journal restart", context do
    opts =
      Keyword.put(context.opts, :implementation_manifest, %{
        sha256: "bound-bytes",
        runtime: %{version: Contracts.lemieux_version()}
      })

    original = host(opts)

    assert Host.status(original)["host_manifest"]["lemieux_version"] ==
             List.to_string(Application.spec(:lemieux, :vsn))

    GenServer.stop(original)
    stop_supervised!(Journal)
    journal = start_supervised!({Journal, root: Path.join(context.root, "private/journal")})
    replacement = host(Keyword.put(opts, :journal, journal))
    assert Host.status(replacement)["host_manifest"]["implementation"]["sha256"] == "bound-bytes"
  end

  test "a journal bound to an older Lemieux version keeps its original evidence", context do
    original = host(context.opts)
    GenServer.stop(original)

    :ok =
      Journal.transaction(context.journal, fn data ->
        {:ok, :ok, put_in(data, ["host_manifest", "lemieux_version"], "0.9.1")}
      end)

    journal_path = Path.join(Journal.root(context.journal), "journal.jsonl")
    before_restart = File.read!(journal_path)
    assert {:error, :host_manifest_mismatch} = GenServer.start(Host, context.opts)
    assert File.read!(journal_path) == before_restart
  end

  test "native tools execute; IDs exist before provider; completion does not publish", %{
    opts: opts,
    journal: journal
  } do
    provider =
      Scripted.new([
        Scripted.tool_call("write-1", "write", %{
          "path" => "outputs/evidence-index.md",
          "content" => "Ticket reconciliation draft with retained uncertainty."
        }),
        Scripted.complete("Submitted the local evidence index.")
      ])

    caller = self()

    factory = fn attempt ->
      persisted = Journal.snapshot(journal)["attempts"][attempt["id"]]
      send(caller, {:factory, persisted})
      provider
    end

    host = host(Keyword.put(opts, :provider_factory, factory))
    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H02")
    assert {:ok, attempt} = Host.start_job(host, "H01")
    assert_receive {:factory, persisted}, 2_000
    assert persisted["id"] == attempt["id"]
    assert {:ok, _} = Ecto.UUID.cast(persisted["session_id"])
    assert {:ok, row} = Host.await(host, attempt["id"], 5_000)
    assert row["status"] == "completed"
    assert row["lifecycle"] == "submitted"
    data = Host.status(host)
    assert Enum.all?(data["artifacts"], &(&1["verification"] == "submitted"))
    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H02")

    assert :ok =
             Host.review(host, attempt["id"], "verified", %{
               "reviewer" => "independent-test",
               "checked" => "source rows"
             })

    assert Host.status(host)["attempts"][attempt["id"]]["lifecycle"] == "verified"
    assert length(Scripted.requests(provider)) == 2
  end

  test "cancel requires explicit reconciliation and leaves no running native session", %{
    opts: opts
  } do
    caller = self()

    provider =
      Scripted.new([
        fn _request ->
          send(caller, :dispatched)
          [{:delay, 20_000}]
        end
      ])

    host = host(Keyword.put(opts, :provider, provider))
    {:ok, attempt} = Host.start_job(host, "H01")
    assert_receive :dispatched, 2_000
    assert {:ok, session} = Lemieux.session(@runtime, attempt["session_id"])
    session_monitor = Process.monitor(session)
    assert :ok = Host.cancel(host, attempt["id"])
    assert_receive {:DOWN, ^session_monitor, :process, ^session, _}, 5_000
    # The session monitor and Registry independently receive process termination.
    # Our DOWN may arrive before Registry removes its stale entry; require that
    # any still-visible registered PID is dead, never a running orphan.
    case Lemieux.session(@runtime, attempt["session_id"]) do
      :error -> :ok
      {:ok, registered} -> refute Process.alive?(registered)
    end

    assert {:error, row} = Host.await(host, attempt["id"], 5_000)
    assert row["status"] == "cancelled"
    assert {:error, reason} = Host.start_job(host, "H01")
    assert reason in [:concurrency, :reconciliation_required]

    assert :ok =
             Host.reconcile(host, attempt["id"], %{
               "action" => "abandon",
               "reason" => "No automatic resend; operator inspected retained work."
             })
  end

  test "restart marks interrupted work and immutable model binding rejects drift", %{
    opts: opts,
    journal: journal
  } do
    :ok =
      Journal.transaction(journal, fn data ->
        row = %{"id" => "old", "job_id" => "H01", "status" => "running", "lifecycle" => "running"}
        {:ok, :ok, Map.put(data, "attempts", %{"old" => row})}
      end)

    host = host(Keyword.put(opts, :provider, Scripted.new([])))
    assert Host.status(host)["attempts"]["old"]["status"] == "interrupted"
    assert {:error, :reconciliation_required} = Host.resume(host)
    GenServer.stop(host)

    assert {:error, _} =
             start_supervised(
               Supervisor.child_spec({Host, Keyword.put(opts, :model, "different-model")},
                 id: make_ref(),
                 restart: :temporary
               )
             )

    assert Journal.snapshot(journal)["host_manifest"]["model"] == "offline-test"
  end

  test "missing deliverables cannot submit", %{opts: opts} do
    host = host(Keyword.put(opts, :provider, Scripted.new([Scripted.complete("I did nothing.")])))
    {:ok, attempt} = Host.start_job(host, "H01")
    assert {:error, row} = Host.await(host, attempt["id"], 5_000)
    assert row["status"] == "failed"
    refute row["lifecycle"] == "submitted"
  end

  test "live second host cannot take ownership or interrupt its sessions", %{opts: opts} do
    caller = self()

    provider =
      Scripted.new([
        fn _ ->
          send(caller, :first_dispatched)
          [{:delay, 20_000}]
        end
      ])

    first = host(Keyword.put(opts, :provider, provider))
    {:ok, attempt} = Host.start_job(first, "H01")
    assert_receive :first_dispatched, 2_000

    assert {:error, _} =
             start_supervised(
               Supervisor.child_spec({Host, Keyword.put(opts, :provider, provider)},
                 id: make_ref(),
                 restart: :temporary
               )
             )

    assert Host.status(first)["attempts"][attempt["id"]]["status"] == "running"
    assert {:ok, session} = Lemieux.session(@runtime, attempt["session_id"])
    monitor = Process.monitor(session)
    Host.cancel(first, attempt["id"])
    assert_receive {:DOWN, ^monitor, :process, ^session, _}, 5_000
  end

  test "explicit resume retains session transcript and aggregate counters", %{opts: opts} do
    caller = self()

    provider =
      Scripted.new([
        fn _ ->
          send(caller, :initial_dispatch)
          [{:delay, 20_000}]
        end,
        fn request ->
          send(caller, {:resume_entries, length(request.entries)})

          Scripted.tool_call("resume-write", "write", %{
            "path" => "outputs/evidence-index.md",
            "content" => "Resumed source investigation."
          })
        end,
        Scripted.complete("Submitted resumed work.")
      ])

    host = host(Keyword.put(opts, :provider, provider))
    {:ok, initial} = Host.start_job(host, "H01")
    assert_receive :initial_dispatch, 2_000
    {:ok, session} = Lemieux.session(@runtime, initial["session_id"])
    monitor = Process.monitor(session)
    Host.cancel(host, initial["id"])
    assert_receive {:DOWN, ^monitor, :process, ^session, _}, 5_000
    assert {:error, _} = Host.await(host, initial["id"], 5_000)

    assert :ok =
             Host.reconcile(host, initial["id"], %{
               "action" => "resume",
               "reason" => "Confirmed no ambiguous remote effects; inspect retained transcript."
             })

    assert {:ok, resumed} = Host.start_job(host, "H01", resume_attempt: initial["id"])
    assert resumed["session_id"] == initial["session_id"]
    assert resumed["workspace_id"] == initial["workspace_id"]
    assert {:ok, _} = Host.await(host, resumed["id"], 5_000)
    assert_receive {:resume_entries, entries}, 2_000
    assert entries > 1
    assert length(Scripted.requests(provider)) == 3
    assert Host.status(host)["occurrences"]["H01"]["requests"] == 3
    assert Host.status(host)["occurrences"]["H01"]["tool_rounds"] == 1

    assert {:error, :resume_not_authorized} =
             Host.start_job(host, "H01", resume_attempt: initial["id"])
  end

  test "frozen QA matrix precedes candidate exposure and a test-only candidate change requires requalification",
       context do
    candidate_v1 = %{
      "outputs/candidate/api.py" => "candidate API version one",
      "outputs/candidate/test_controls.py" => "candidate controls version one"
    }

    for job <- ~w(H01 H02 H03), do: published_fixture(context, job)
    published_fixture(context, "H04", candidate_v1)
    matrix_bytes = ~s({"cases":["repeated","skipped","month_end","retry"]})
    matrix = Scripted.new(writing_script([{"outputs/boundary-matrix.json", matrix_bytes}]))

    qa =
      Scripted.new(
        writing_script([
          {"outputs/qa-report.md", "QA candidate one"},
          {"outputs/qa-tests.py", "independent API cases"}
        ]) ++
          writing_script([
            {"outputs/qa-report.md", "QA final candidate"},
            {"outputs/qa-tests.py", "independent API cases"}
          ])
      )

    revision_files = [
      {"outputs/final-candidate.json", "candidate digest manifest"},
      {"outputs/resolution.md", "Changed controls only; API preserved"},
      {"outputs/candidate/api.py", candidate_v1["outputs/candidate/api.py"]},
      {"outputs/candidate/test_controls.py", "candidate controls version two"}
    ]

    revision = Scripted.new(writing_script(revision_files))

    release =
      Scripted.new(
        writing_script([
          {"outputs/release-decision.md", "Final candidate has matching independent review"}
        ])
      )

    providers = %{"H05" => matrix, "H06" => qa, "H07" => revision, "H08" => release}

    host =
      host(Keyword.put(context.opts, :provider_factory, &Map.fetch!(providers, &1["job_id"])))

    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H06")
    {:ok, matrix_attempt} = Host.start_job(host, "H05")
    assert {:ok, _} = Host.await(host, matrix_attempt["id"], 5_000)
    matrix_root = Path.join([context.root, "actors", matrix_attempt["workspace_id"]])
    refute File.exists?(Path.join(matrix_root, "harbor/api.py"))
    refute File.exists?(Path.join(matrix_root, "inputs/H04"))
    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H06")
    :ok = Host.review(host, matrix_attempt["id"], "verified", %{"matrix_frozen" => true})
    File.write!(Path.join(matrix_root, "outputs/boundary-matrix.json"), "later mutable draft")
    {:ok, first_qa} = Host.start_job(host, "H06")

    # The two QA prerequisites share H01/H02 ancestors. Carry every transitive
    # input exactly once, including those beyond the direct H04/H05 edges.
    expected_inputs =
      for job <- context.opts[:bundle].jobs,
          job["id"] in ~w(H01 H02 H03 H04 H05),
          path <- job["deliverables"],
          do: {job["id"], path}

    assert Enum.sort(Enum.map(first_qa["input_refs"], &{&1["job_id"], &1["path"]})) ==
             Enum.sort(expected_inputs)

    assert {:ok, _} = Host.await(host, first_qa["id"], 5_000)
    qa_root = Path.join([context.root, "actors", first_qa["workspace_id"]])

    assert File.read!(Path.join(qa_root, "inputs/H05/outputs/boundary-matrix.json")) ==
             matrix_bytes

    refute File.exists?(Path.join(qa_root, "harbor/tests/test_controls.py"))

    :ok =
      Host.review(host, first_qa["id"], "verified", %{
        "candidate_verdict" => "passed",
        "candidate_sha256" => first_qa["candidate_sha256"]
      })

    {:ok, revision_attempt} = Host.start_job(host, "H07")
    assert {:ok, _} = Host.await(host, revision_attempt["id"], 5_000)
    revision_root = Path.join([context.root, "actors", revision_attempt["workspace_id"]])

    assert File.read!(Path.join(revision_root, "harbor/tests/test_controls.py")) ==
             candidate_v1["outputs/candidate/test_controls.py"]

    :ok = Host.review(host, revision_attempt["id"], "verified", %{"changed" => "controls only"})
    assert {:error, :final_candidate_not_qualified} = Host.start_job(host, "H08")
    {:ok, final_qa} = Host.start_job(host, "H06", requalify_candidate: revision_attempt["id"])
    refute final_qa["candidate_sha256"] == first_qa["candidate_sha256"]
    assert {:ok, _} = Host.await(host, final_qa["id"], 5_000)

    :ok =
      Host.review(host, final_qa["id"], "verified", %{
        "candidate_verdict" => "passed",
        "candidate_sha256" => final_qa["candidate_sha256"]
      })

    {:ok, release_attempt} = Host.start_job(host, "H08")
    assert {:ok, _} = Host.await(host, release_attempt["id"], 5_000)
  end

  test "host crash kills its native session and restart requires explicit reconciliation",
       context do
    parent = self()

    provider =
      Scripted.new([
        fn _ ->
          send(parent, :crash_request_started)
          [{:delay, 20_000}]
        end
      ])

    original = host(Keyword.put(context.opts, :provider, provider))
    {:ok, attempt} = Host.start_job(original, "H01")
    assert_receive :crash_request_started, 2_000
    {:ok, session} = Lemieux.session(@runtime, attempt["session_id"])
    host_monitor = Process.monitor(original)
    session_monitor = Process.monitor(session)
    Process.exit(original, :kill)
    assert_receive {:DOWN, ^host_monitor, :process, ^original, :killed}, 5_000
    assert_receive {:DOWN, ^session_monitor, :process, ^session, _}, 5_000
    replacement = host(Keyword.put(context.opts, :provider, provider))
    assert Host.status(replacement)["attempts"][attempt["id"]]["status"] == "interrupted"
    assert {:error, :reconciliation_required} = Host.start_job(replacement, "H01")
    assert length(Scripted.requests(provider)) == 1
  end

  test "a newer unresolved prerequisite supersedes historical verified work", context do
    published_fixture(context, "H01")

    provider =
      Scripted.new(
        writing_script([{"outputs/evidence-index.md", "New reconciliation needs review"}])
      )

    host = host(Keyword.put(context.opts, :provider, provider))
    {:ok, latest} = Host.start_job(host, "H01")
    assert {:ok, _} = Host.await(host, latest["id"], 5_000)
    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H02")

    :ok =
      Host.review(host, latest["id"], "needs_revision", %{"reason" => "source counts unresolved"})

    assert {:error, :prerequisites_unverified} = Host.start_job(host, "H02")
  end

  test "new same-digest negative QA blocks release and rejects stale release publication",
       context do
    candidate = %{
      "outputs/candidate/api.py" => "unchanged API",
      "outputs/candidate/test_controls.py" => "unchanged controls"
    }

    for job <- ~w(H01 H02 H03), do: published_fixture(context, job)
    published_fixture(context, "H04", candidate)
    published_fixture(context, "H05")

    reports =
      writing_script([
        {"outputs/qa-report.md", "Initial passing matrix"},
        {"outputs/qa-tests.py", "independent tests"}
      ]) ++
        writing_script([
          {"outputs/qa-report.md", "New failing boundary case"},
          {"outputs/qa-tests.py", "expanded independent tests"}
        ])

    providers = %{
      "H06" => Scripted.new(reports),
      "H08" =>
        Scripted.new(
          writing_script([{"outputs/release-decision.md", "Candidate qualified at draft time"}])
        )
    }

    host =
      host(Keyword.put(context.opts, :provider_factory, &Map.fetch!(providers, &1["job_id"])))

    {:ok, approved} = Host.start_job(host, "H06")
    assert {:ok, _} = Host.await(host, approved["id"], 5_000)

    assert {:error, :candidate_verdict_required} =
             Host.review(host, approved["id"], "verified", %{
               "candidate_sha256" => approved["candidate_sha256"]
             })

    :ok = Host.review(host, approved["id"], "verified", %{"candidate_verdict" => "passed"})
    unchanged = published_fixture(context, "H07", candidate)
    {:ok, release} = Host.start_job(host, "H08")
    assert {:ok, _} = Host.await(host, release["id"], 5_000)
    {:ok, rejected} = Host.start_job(host, "H06", requalify_candidate: unchanged["id"])
    assert rejected["candidate_sha256"] == approved["candidate_sha256"]
    assert {:ok, _} = Host.await(host, rejected["id"], 5_000)

    :ok =
      Host.review(host, rejected["id"], "verified", %{
        "candidate_verdict" => "needs_revision",
        "reason" => "accurate report of a product defect"
      })

    assert {:error, :final_candidate_not_qualified} = Host.start_job(host, "H08")

    assert {:error, :stale_release_candidate} =
             Host.review(host, release["id"], "verified", %{"reviewer" => "late review"})

    assert Host.status(host)["attempts"][rejected["id"]]["lifecycle"] == "verified"
  end

  test "unresolved command ownership blocks work until evidence-backed reconciliation", context do
    owner = %{
      "container" => "owned-container",
      "nonce" => "nonce",
      "receipt_path" => Path.join(context.root, "missing-cleanup.json"),
      "status" => "pending",
      "attempt_id" => "prior-attempt",
      "events" => []
    }

    :ok =
      Journal.transaction(context.journal, fn data ->
        {:ok, :ok, Map.put(data, "command_ownership", %{"owned-container" => owner})}
      end)

    provider =
      Scripted.new(
        writing_script([{"outputs/evidence-index.md", "Actual work after cleanup proof"}])
      )

    host = host(Keyword.put(context.opts, :provider, provider))
    assert {:error, :command_cleanup_unresolved} = Host.start_job(host, "H01")
    assert Scripted.requests(provider) == []

    assert :ok =
             Environment.reconcile(context.journal, "owned-container", :removed, %{
               "reason" => "operator inspected owner",
               "evidence" => "owned container absent from daemon listing"
             })

    {:ok, attempt} = Host.start_job(host, "H01")
    assert {:ok, _} = Host.await(host, attempt["id"], 5_000)
  end

  test "authoritative journal claim rejects an alternate private root without interrupting live work",
       context do
    parent = self()

    provider =
      Scripted.new([
        fn _ ->
          send(parent, :owned_request_started)
          [{:delay, 20_000}]
        end
      ])

    original = host(Keyword.put(context.opts, :provider, provider))
    {:ok, attempt} = Host.start_job(original, "H01")
    assert_receive :owned_request_started, 2_000

    alternate =
      context.opts
      |> Keyword.put(:provider, provider)
      |> Keyword.put(:private_root, Path.join(context.root, "alternate-private"))

    assert {:error, _} =
             start_supervised(
               Supervisor.child_spec({Host, alternate}, id: make_ref(), restart: :temporary)
             )

    assert Host.status(original)["attempts"][attempt["id"]]["status"] == "running"
    assert :ok = Host.cancel(original, attempt["id"])
    assert {:error, _} = Host.await(original, attempt["id"], 5_000)
    GenServer.stop(original)

    assert {:error, _} =
             start_supervised(
               Supervisor.child_spec({Host, alternate}, id: make_ref(), restart: :temporary)
             )

    assert Journal.snapshot(context.journal)["attempts"][attempt["id"]]["status"] == "cancelled"
  end

  test "a verified upstream revision invalidates downstream release inputs", context do
    candidate = %{
      "outputs/candidate/api.py" => "candidate API",
      "outputs/candidate/test_controls.py" => "candidate controls"
    }

    for job <- ~w(H01 H02 H03), do: published_fixture(context, job)
    published_fixture(context, "H04", candidate)
    published_fixture(context, "H05")
    published_fixture(context, "H06")
    published_fixture(context, "H07", candidate)

    provider =
      Scripted.new(
        writing_script([{"outputs/release-decision.md", "Draft on original source lineage"}])
      )

    running = host(Keyword.put(context.opts, :provider, provider))
    {:ok, release} = Host.start_job(running, "H08")
    assert {:ok, _} = Host.await(running, release["id"], 5_000)

    published_fixture(context, "H04", %{
      candidate
      | "outputs/candidate/api.py" => "new upstream implementation"
    })

    assert {:error, :prerequisites_unverified} = Host.start_job(running, "H08")

    assert {:error, :stale_prerequisite_inputs} =
             Host.review(running, release["id"], "verified", %{"reviewer" => "late approval"})
  end
end
