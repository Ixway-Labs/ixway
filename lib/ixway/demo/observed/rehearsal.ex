defmodule Ixway.Demo.Observed.Rehearsal do
  @moduledoc """
  Integrated offline run: native Lemieux → admission → Ixway → mock, real tools,
  immutable handoff and ordinary derive/extract workers. Runs only after fresh
  database creation. Every failure retains the owned directory and database.
  """
  import Ecto.Query

  alias Ixway.Demo.Observed.{
    Artifacts,
    Budget,
    Contracts,
    Gate,
    Host,
    Journal,
    Mock,
    Profile,
    Server
  }

  alias Ixway.Gateway.{Keys, Registry}
  alias Ixway.Observe.{CaptureBody, Chain, RawCapture, RequestRecord, Sessions}
  alias Ixway.Observe.Extract
  alias Ixway.Observe.Extract.{CallInsight, SessionInsight, TurnInsight}
  alias Ixway.Org
  alias Ixway.Repo

  @doc "Returns the request, time, token and spend bounds for the offline rehearsal."
  @spec limits() :: map()
  def limits do
    %{
      "request_bytes" => 131_072,
      "output_tokens" => 4_096,
      "workload_requests" => 48,
      "analysis_requests" => 96,
      "occurrence_requests" => 24,
      "concurrency" => 1,
      "request_microdollars" => 400_000,
      "total_microdollars" => 57_600_000,
      "wall_ms" => 5_400_000
    }
  end

  @doc "Exercises admission, tools and observation against the local mock workload."
  @spec run(Path.t(), keyword()) :: map()
  def run(root, container \\ []) do
    {:ok, resources} = Agent.start_link(fn -> [] end)
    old_gateway = Application.get_env(:ixway, Ixway.Gateway)
    old_extract = Application.get_env(:ixway, Extract)

    report =
      try do
        run_owned(root, resources, container)
      after
        Enum.each(Agent.get(resources, & &1), &stop/1)
        Enum.each(~w(e19 e07 e09 e12 e17 analysis), &Keys.revoke_key_system("observed:" <> &1))
        Application.put_env(:ixway, Ixway.Gateway, old_gateway)
        Application.put_env(:ixway, Extract, old_extract)
        Registry.reload()
        Agent.stop(resources)
      end

    names = Enum.map(~w(e19 e07 e09 e12 e17 analysis), &("observed:" <> &1))
    statuses = Repo.all(from k in Ixway.Gateway.Key, where: k.name in ^names, select: k.status)

    unless length(statuses) == 6 and Enum.all?(statuses, &(&1 == "revoked")),
      do: raise("owned key cleanup incomplete")

    Map.put(report, :cleanup, %{revoked_keys: 6, owned_listeners_stopped: true})
  end

  defp track(resources, pid), do: Agent.update(resources, &[pid | &1])

  # Operator-only fresh root; source paths are fixed, submitted paths are private
  # hash-checked artifact records, and the reproduction filename is fixed.
  # sobelow_skip ["Traversal.FileModule"]
  defp run_owned(root, resources, container) do
    {:ok, bundle} = Contracts.load(Path.expand("priv/demo/observed"))
    {:ok, journal} = Journal.start_link(root: Path.join(root, "private"))
    track(resources, journal)
    :ok = Budget.configure(journal, limits())
    {:ok, state} = Agent.start_link(fn -> %{hits: [], steps: %{}} end)
    track(resources, state)
    {:ok, stub} = Bandit.start_link(plug: {Mock, [state: state]}, ip: {127, 0, 0, 1}, port: 0)
    track(resources, stub)
    {:ok, {_, port}} = ThousandIsland.listener_info(stub)
    Application.put_env(:ixway, Ixway.Gateway, Profile.topology("http://127.0.0.1:#{port}"))
    Registry.reload()
    {:ok, server, url} = Server.start_link()
    track(resources, server)
    actors = Profile.actors()

    {:ok, analysis_key, analysis_token} =
      Keys.create_key_system(%{
        name: "observed:analysis",
        role: "extraction",
        raw_capture: true,
        expires_at: DateTime.utc_now() |> DateTime.add(7200) |> DateTime.truncate(:second)
      })

    :ok = Org.ensure_key_principal(analysis_key)

    tokens =
      Map.new(actors, fn {id, actor} ->
        {actor.token,
         %{
           lane: "workload",
           jobs: bundle.jobs |> Enum.filter(&(&1["actor_id"] == id)) |> Enum.map(& &1["id"])
         }}
      end)

    tokens = Map.put(tokens, analysis_token, %{lane: "analysis", jobs: []})

    {:ok, gate, endpoint} =
      Gate.start_link(
        gateway: url,
        journal: journal,
        tokens: tokens,
        models: %{"workload" => "harbor-work", "analysis" => "harbor-analysis"},
        limits: limits()
      )

    track(resources, gate)
    denials = verify_ingress_denials(endpoint, actors["e19"].token, journal)
    {:ok, runtime} = Lemieux.Supervisor.start_link(name: Ixway.Demo.Observed.Lemieux)
    track(resources, runtime)

    factory = fn attempt ->
      connection =
        Lemieux.Ixway.new(
          endpoint: endpoint,
          api_key: actors[attempt["actor_id"]].token,
          headers: [
            {"x-ixway-workflow", attempt["job_id"]},
            {"x-ixway-environment", "offline-observed-rehearsal"},
            {"x-ixway-workflow-version", bundle.jobs_sha256}
          ]
        )

      {:ok, discovered} = Lemieux.Ixway.discover(connection)
      Lemieux.Ixway.provider(discovered, max_retries: 0, propagate_trace_context: false)
    end

    Application.put_env(:ixway, Extract,
      backend: :openai,
      base_url: endpoint <> "/v1",
      api_key: analysis_token,
      model: "harbor-analysis",
      session_tier: true,
      call_min_bytes: 1
    )

    {:ok, host} =
      Host.start_link(
        journal: journal,
        container: container,
        private_root: Path.join(root, "private"),
        workspace_root: Path.join(root, "workspaces"),
        bundle: bundle,
        provider_factory: factory,
        model: "ixway:harbor-work",
        profile: "offline_rehearsal",
        supervisor: Ixway.Demo.Observed.Lemieux,
        implementation_manifest: Map.drop(source_manifest(), [:files]),
        run_id: Path.basename(root)
      )

    track(resources, host)

    try do
      {:ok, first} = Host.start_job(host, "H01")
      {:ok, _} = Host.await(host, first["id"], 60_000)
      first_artifact = Artifacts.published(journal)
      if first_artifact != [], do: raise("model completion published unverified work")

      source_rows =
        File.read!(Path.join(bundle.source_root, "harbor/sources/tickets.json"))
        |> Jason.decode!()

      submission =
        Journal.snapshot(journal)["artifacts"] |> Enum.find(&(&1["attempt_id"] == first["id"]))

      text = File.read!(submission["private_path"])

      unless Enum.all?(source_rows, &String.contains?(text, &1["id"] <> " " <> &1["source_ref"])),
        do: raise("source rows not reconciled")

      :ok =
        Host.review(host, first["id"], "verified", %{
          "reviewer" => "offline-source-index-check",
          "rows" => length(source_rows),
          "scope" => "source references only; live semantic review pending"
        })

      {:ok, second} = Host.start_job(host, "H02")
      {:ok, _} = Host.await(host, second["id"], 60_000)

      result_path =
        Path.join([
          root,
          "workspaces",
          second["workspace_id"],
          "outputs/reproduction-result.json"
        ])

      rows = File.read!(result_path) |> Jason.decode!()
      unless length(rows) == 2, do: raise("baseline reproduction did not expose duplicate")

      :ok =
        Host.review(host, second["id"], "verified", %{
          "reviewer" => "offline-public-api-check",
          "actual_count" => length(rows),
          "expected_count" => 1,
          "command_exit" => 1,
          "meaning" => "reproduction succeeded; product remains defective"
        })

      :ok = Ixway.Observe.sync(10_000)
      derive = drain(:derive)
      extract = drain(:extract)
      :ok = Ixway.Observe.sync(10_000)
      analysis_derive = drain(:derive)
      wait_for_turn_quiet_window()
      turn_extract = drain(:extract)
      :ok = Ixway.Observe.sync(10_000)
      drain(:derive)
      Budget.stop(journal)
      report = report(journal, state, actors, analysis_key.id)

      audit =
        Ixway.Audit.run(nil,
          run_timeout_ms: 120_000,
          check_timeout_ms: 10_000,
          statement_timeout_ms: 5_000
        )

      Map.merge(report, %{
        derive: derive,
        extract: extract,
        analysis_derive: analysis_derive,
        turn_extract: turn_extract,
        audit: audit,
        world_sha256: bundle.world_sha256,
        jobs_sha256: bundle.jobs_sha256,
        baseline_failure_retained: %{expected: 1, actual: 2, exit_status: 1},
        source:
          "authored fictional world; scripted offline model; executed tools and ordinary analysis pipeline",
        denied_ingress: denials
      })
    after
      Budget.stop(journal)
      Host.stop(host)
    end
  end

  defp verify_ingress_denials(endpoint, token, journal) do
    headers = [{"authorization", "Bearer " <> token}, {"x-ixway-workflow", "H01"}]

    body = %{
      "model" => "harbor-work",
      "messages" => [%{"role" => "user", "content" => "denied probe"}],
      "max_tokens" => 1
    }

    {:ok, denied_path} = Req.get(endpoint <> "/admin", headers: headers, retry: false)

    {:ok, denied_model} =
      Req.post(endpoint <> "/v1/chat/completions",
        headers: headers,
        json: Map.put(body, "model", "unapproved"),
        retry: false
      )

    {:ok, denied_bytes} =
      Req.post(endpoint <> "/v1/chat/completions",
        headers: headers,
        body: String.duplicate("x", limits()["request_bytes"] + 1),
        retry: false
      )

    Budget.stop(journal)

    {:ok, denied_stop} =
      Req.post(endpoint <> "/v1/chat/completions", headers: headers, json: body, retry: false)

    :ok = Budget.resume(journal)

    statuses = %{
      path: denied_path.status,
      model: denied_model.status,
      bytes: denied_bytes.status,
      stopped: denied_stop.status
    }

    unless statuses == %{path: 403, model: 429, bytes: 413, stopped: 429},
      do: raise("ingress denial failed")

    unless Journal.snapshot(journal)["budget"]["reservations"] == [],
      do: raise("denied probes reserved work")

    statuses
  end

  defp drain(queue) do
    # Only due jobs run; normal session quiet-window work stays scheduled.
    Oban.drain_queue(
      queue: queue,
      with_limit: 200,
      with_safety: false,
      with_scheduled: DateTime.utc_now()
    )
  end

  defp wait_for_turn_quiet_window do
    due =
      Repo.all(
        from j in Oban.Job,
          where: j.queue == "extract" and j.state == "scheduled",
          select: %{args: j.args, at: j.scheduled_at}
      )
      |> Enum.filter(&Map.has_key?(&1.args, "turn_id"))
      |> Enum.map(&DateTime.diff(&1.at, DateTime.utc_now(), :millisecond))
      |> Enum.max(fn -> 0 end)

    # Honor the ordinary two-minute debounce on the real clock. Session work
    # remains scheduled for its ordinary thirty-minute eligibility boundary.
    if due > 125_000, do: raise("unexpected turn quiet window")

    if due > 0 do
      receive do
      after
        due + 1_000 -> :ok
      end
    end
  end

  defp report(journal, state, actors, analysis_id) do
    records = Repo.all(from r in RequestRecord, order_by: r.inserted_at)
    reservations = Journal.snapshot(journal)["budget"]["reservations"]
    ids = Enum.map(reservations, &get_in(&1, ["receipt", "gateway_request_id"]))

    unless Enum.sort(ids) == Enum.sort(Enum.map(records, & &1.id)),
      do: raise("gateway receipts did not reconcile")

    data = Journal.snapshot(journal)
    mapping = Org.mapping()

    Enum.each(reservations, &verify_custody(&1, data, records, actors, mapping))

    rows =
      Enum.map(records, fn row ->
        capture = Repo.get_by!(RawCapture, gateway_request_id: row.id)

        %{
          "id" => row.id,
          "key_id" => row.virtual_key_id,
          "principal_id" => principal_id(row, mapping),
          "session_id" => row.derived_session_id,
          "asserted_session_id" => row.session_id,
          "conversation_id" => row.conversation_id,
          "request_class" => row.request_class,
          "workflow" => row.workflow_name,
          "status" => row.status,
          "backend" => row.backend_id,
          "model" => row.resolved_model,
          "unpriced" => row.unpriced,
          "cost_usd" => row.cost_usd,
          "captured_bytes" => byte_size(CaptureBody.request_body(capture)),
          "analysis" => row.virtual_key_id == analysis_id
        }
      end)

    coverage =
      Repo.all(
        from j in Oban.Job,
          where: j.queue == "extract",
          select: %{state: j.state, args: j.args, errors: j.errors, scheduled_at: j.scheduled_at}
      )

    call_count = Repo.aggregate(CallInsight, :count)
    turn_count = Repo.aggregate(TurnInsight, :count)
    if call_count == 0 or turn_count == 0, do: raise("ordinary analysis did not complete")

    outputs =
      Repo.all(
        from o in "outputs", select: %{kind: o.kind, locator: o.locator, provenance: o.provenance}
      )

    expected = ~w(outputs/evidence-index.md outputs/reproduction.py outputs/ticket-brief.md)

    unless Enum.all?(expected, fn path -> Enum.any?(outputs, &(&1.locator == path)) end),
      do: raise("native file output coverage incomplete")

    manifest = source_manifest()

    unless manifest.sha256 == get_in(data, ["host_manifest", "implementation", "sha256"]),
      do: raise("rehearsal source changed since the host started")

    %{
      schema_version: 1,
      profile: "offline_rehearsal",
      database: Repo.config()[:database],
      completed_at: DateTime.utc_now(),
      external_provider_calls: 0,
      actual_requests: rows,
      actor_custody: Map.new(actors, fn {id, a} -> {id, Map.drop(a, [:token])} end),
      upstream_hits: Agent.get(state, & &1.hits),
      journal: data,
      analysis_coverage: coverage,
      analysis_rows: %{
        calls: call_count,
        turns: turn_count,
        sessions: Repo.aggregate(SessionInsight, :count)
      },
      outputs: outputs,
      source_manifest: manifest,
      analysis_backend: "ordinary OpenAI backend against local protocol mock",
      unsupported_output_tools: [
        "harbor_command (command evidence remains in transcript/journal)"
      ],
      quiet_window: %{
        seconds: Sessions.settle_after_seconds(),
        policy: "scheduled sessions remain pending; timestamps unchanged"
      },
      ledger_chain: Chain.verify()
    }
  end

  defp verify_custody(%{"lane" => "workload"} = reservation, data, records, actors, mapping) do
    attempt = data["attempts"][reservation["attempt_id"]] || raise("missing attempt correlation")
    request = Enum.find(records, &(&1.id == reservation["receipt"]["gateway_request_id"]))

    unless request.virtual_key_id == actors[attempt["actor_id"]].key_id and
             reservation["native_session_id"] == attempt["session_id"] and
             principal_id(request, mapping) == actors[attempt["actor_id"]].person_id,
           do: raise("actor/session custody did not reconcile")
  end

  defp verify_custody(_reservation, _data, _records, _actors, _mapping), do: :ok

  defp principal_id(request, mapping) do
    identity =
      request
      |> Map.take([:project_id, :asserted_user, :account_uuid, :application])
      |> Map.put(:key_id, request.virtual_key_id)

    case Org.resolve(identity, mapping) do
      {:principal, id} -> id
      :unattributed -> nil
    end
  end

  @doc "Exact implementation/source bytes, including the installed runtime lock."
  @spec source_manifest() :: map()
  # Fixed repository globs selected by this harness, with no caller path input.
  # sobelow_skip ["Traversal.FileModule"]
  def source_manifest do
    paths =
      Path.wildcard("lib/**/*.{ex,exs,heex}") ++
        Path.wildcard("config/**/*.{ex,exs}") ++
        Path.wildcard("test/**/*.{ex,exs}") ++
        Path.wildcard("qualification/*.exs") ++
        Path.wildcard("priv/demo/observed/**/*", match_dot: true) ++
        [
          "lib/mix/tasks/ixway.demo.observed.ex",
          "scripts/observed_oracle.py",
          "scripts/observed_runtime_export.py",
          "scripts/test_stress.sh",
          "mix.exs",
          ".tool-versions",
          "mix.lock"
        ]

    hashes =
      paths
      |> Enum.filter(&File.regular?/1)
      |> Enum.sort()
      |> Map.new(&{&1, Contracts.sha(File.read!(&1))})

    %{
      files: hashes,
      sha256: Contracts.sha(:erlang.term_to_binary(hashes, [:deterministic])),
      elixir: System.version(),
      otp: System.otp_release(),
      lemieux: Contracts.lemieux_version()
    }
  end

  defp stop(pid) do
    GenServer.stop(pid, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end
end
