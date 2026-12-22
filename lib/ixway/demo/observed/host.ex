defmodule Ixway.Demo.Observed.Host do
  @moduledoc """
  Durable standalone observed-work host. No work starts on boot or resume.

  `start_job/3` persists attempt and native session UUIDs before provider creation.
  A provider_factory receives that public attempt map; its credentials never enter
  the journal. Fixed providers are accepted only in offline_rehearsal. Generation
  factories must return a native Lemieux.Ixway provider. The separately owned
  request gate enforces shared request admission; host hooks bound occurrence-wide
  tool calls and turns. `review/4` is independent of model completion/submission.
  Crash recovery interrupts active attempts; `reconcile/3` records an operator
  decision before an explicit `start_job(..., resume_attempt: id)` can dispatch.
  """
  use GenServer
  alias Ixway.Demo.Observed.{Artifacts, Contracts, Environment, Journal, Store, Workspace}
  alias Lemieux.Session
  alias Lemieux.Store.JSONL

  @doc "Starts the observed-work host without admitting a job."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Checks the job's prerequisites and starts a tracked attempt."
  @spec start_job(GenServer.server(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:skipped, term()}
  def start_job(host, job, opts \\ []), do: GenServer.call(host, {:start, job, opts}, 30_000)

  @doc "Waits for an attempt to finish up to the caller's time limit."
  @spec await(GenServer.server(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def await(host, attempt, timeout_ms \\ 30_000),
    do: GenServer.call(host, {:await, attempt, timeout_ms}, timeout_ms + 1_000)

  @doc "Returns the current durable run snapshot."
  @spec status(GenServer.server()) :: map()
  def status(host), do: GenServer.call(host, :status)

  @doc "Requests cancellation for one tracked attempt."
  @spec cancel(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def cancel(host, attempt), do: GenServer.call(host, {:cancel, attempt})

  @doc "Submits the reviewer's verdict and receipt for a completed attempt."
  @spec review(GenServer.server(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def review(host, attempt, verdict, receipt),
    do: GenServer.call(host, {:review, attempt, verdict, receipt})

  @doc "Applies an explicit decision to an attempt whose outcome needs reconciliation."
  @spec reconcile(GenServer.server(), String.t(), map()) :: :ok | {:error, term()}
  def reconcile(host, attempt, decision),
    do: GenServer.call(host, {:reconcile, attempt, decision})

  @doc "Stops admission of new work for this run."
  @spec stop(GenServer.server()) :: :ok
  def stop(host), do: GenServer.call(host, :stop)

  @doc "Restores admission after reconciliation without launching further work."
  @spec resume(GenServer.server()) :: :ok | {:error, term()}
  def resume(host), do: GenServer.call(host, :resume)

  @impl true
  def init(opts) do
    if Keyword.get(opts, :profile) == "offline_rehearsal" do
      claim(opts)
    else
      {:stop, :generation_requires_qualified_execution_packet}
    end
  end

  defp claim(opts) do
    {module, store} =
      JSONL.new(Path.join(Journal.root(Keyword.fetch!(opts, :journal)), "host-claim"))

    case module.lock(store, "host") do
      {:ok, lock} ->
        claim = {module, store, lock}

        case initialize(opts, claim) do
          {:ok, state} ->
            {:ok, state}

          error ->
            module.unlock(store, "host", lock)
            error
        end

      {:error, _reason} ->
        {:stop, :host_already_running}
    end
  end

  defp initialize(opts, claim) do
    journal = Keyword.fetch!(opts, :journal)
    :ok = Environment.recover_cleanup(journal)

    limits =
      Map.merge(
        %{
          "attempts" => 3,
          "requests" => 24,
          "tool_rounds" => 12,
          "tools" => 48,
          "job_wall_ms" => 600_000,
          "active" => 1,
          "output_tokens" => 4096
        },
        Keyword.get(opts, :limits, %{})
      )

    state = %{
      opts: opts,
      journal: journal,
      bundle: Keyword.fetch!(opts, :bundle),
      limits: limits,
      active: %{},
      waiters: %{},
      host_claim: claim,
      stopped: Map.get(Journal.snapshot(journal), "host_stopped", false)
    }

    manifest = %{
      "private_root" => Path.expand(Keyword.fetch!(opts, :private_root)),
      "world_sha256" => state.bundle.world_sha256,
      "jobs_sha256" => state.bundle.jobs_sha256,
      "source_hashes" => state.bundle.source_hashes,
      "model" => Keyword.fetch!(opts, :model),
      "limits" => limits,
      "profile" => Keyword.fetch!(opts, :profile),
      "lemieux_version" => Contracts.lemieux_version(),
      "implementation" => Keyword.get(opts, :implementation_manifest)
    }

    # Compare the JSON representation that survives a journal restart, including
    # nested implementation metadata supplied with atom keys by the coordinator.
    manifest = manifest |> Jason.encode!() |> Jason.decode!()

    case Journal.transaction(journal, fn data ->
           bind_manifest(data, manifest)
         end) do
      :ok ->
        Journal.transaction(journal, fn data ->
          attempts = Map.new(Map.get(data, "attempts", %{}), &interrupt_attempt/1)
          {:ok, :ok, Map.put(data, "attempts", attempts)}
        end)

        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  defp bind_manifest(data, manifest) do
    case data["host_manifest"] do
      nil -> {:ok, :ok, Map.put(data, "host_manifest", manifest)}
      ^manifest -> {:ok, :ok, data}
      _ -> {:error, :host_manifest_mismatch}
    end
  end

  defp interrupt_attempt({id, %{"status" => "running"} = row}) do
    {id,
     Map.merge(row, %{"status" => "interrupted", "lifecycle" => "blocked", "reconciled" => false})}
  end

  defp interrupt_attempt(entry), do: entry

  @impl true
  def handle_call({:await, id, timeout}, from, state) when is_integer(timeout) and timeout > 0 do
    row = get_in(Journal.snapshot(state.journal), ["attempts", id])

    cond do
      is_nil(row) ->
        {:reply, {:error, :unknown_attempt}, state}

      row["status"] != "running" and not Map.has_key?(state.active, id) ->
        {:reply, outcome(row), state}

      true ->
        tag = make_ref()
        timer = Process.send_after(self(), {:await_timeout, id, tag}, timeout)

        waiters =
          Map.update(state.waiters, id, [{from, tag, timer}], &(&1 ++ [{from, tag, timer}]))

        {:noreply, %{state | waiters: waiters}}
    end
  end

  def handle_call(:status, _from, state), do: {:reply, Journal.snapshot(state.journal), state}

  def handle_call(:stop, _from, state) do
    Enum.each(state.active, fn {_id, worker} -> Process.exit(worker.pid, :kill) end)

    Journal.transaction(state.journal, fn data ->
      {:ok, :ok, Map.put(data, "host_stopped", true)}
    end)

    {:reply, :ok, %{state | stopped: true}}
  end

  def handle_call(:resume, _from, state) do
    data = Journal.snapshot(state.journal)

    ambiguous =
      Enum.any?(
        Map.values(data["attempts"] || %{}),
        &(&1["status"] == "interrupted" and not &1["reconciled"])
      )

    if ambiguous or Environment.unresolved?(state.journal) do
      {:reply, {:error, :reconciliation_required}, state}
    else
      Journal.transaction(state.journal, fn data ->
        {:ok, :ok, Map.put(data, "host_stopped", false)}
      end)

      {:reply, :ok, %{state | stopped: false}}
    end
  end

  def handle_call({:cancel, id}, _from, state) do
    case state.active[id] do
      nil ->
        {:reply, {:error, :not_running}, state}

      worker ->
        update_attempt(
          state.journal,
          id,
          &Map.merge(&1, %{
            "status" => "cancelled",
            "lifecycle" => "blocked",
            "reconciled" => false
          })
        )

        Process.exit(worker.pid, :kill)
        {:reply, :ok, state}
    end
  end

  def handle_call({:reconcile, id, decision}, _from, state) do
    result =
      Journal.transaction(state.journal, fn data ->
        row = get_in(data, ["attempts", id])

        if not is_nil(row) and row["status"] in ["interrupted", "cancelled", "failed"] and
             is_map(decision) and
             decision["action"] in ["resume", "abandon"] and is_binary(decision["reason"]) do
          row = Map.merge(row, %{"reconciled" => true, "reconciliation" => decision})
          {:ok, :ok, put_in(data, ["attempts", id], row)}
        else
          {:error, :invalid_reconciliation}
        end
      end)

    {:reply, result, state}
  end

  def handle_call({:review, id, verdict, receipt}, _from, state) do
    data = Journal.snapshot(state.journal)
    attempt = get_in(data, ["attempts", id])

    result =
      with :ok <- review_allowed(data, attempt, verdict, receipt),
           do: Artifacts.review(state.journal, id, verdict, receipt)

    {:reply, result, state}
  end

  def handle_call({:start, job_id, opts}, _from, state) do
    with :ok <- admission(state, job_id, opts),
         {:ok, attempt} <- allocate(state, job_id, opts) do
      parent = self()
      {pid, ref} = spawn_monitor(fn -> execute(parent, state, attempt, opts) end)
      active = Map.put(state.active, attempt["id"], %{pid: pid, ref: ref})
      {:reply, {:ok, attempt}, %{state | active: active}}
    else
      {:error, :conditional_not_requested} ->
        Journal.record(state.journal, "job_skipped", %{
          "job_id" => job_id,
          "reason" => "H10 reviewer did not request substantive corrections"
        })

        {:reply, {:skipped, :conditional_not_requested}, state}

      error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_info({:attempt_result, id, result}, state) do
    case result do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        update_attempt(state.journal, id, fn row ->
          merge_running(row, %{
            "status" => "failed",
            "lifecycle" => "blocked",
            "error" => safe_reason(reason),
            "reconciled" => false
          })
        end)
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.active, fn {_id, worker} -> worker.ref == ref end) do
      nil ->
        {:noreply, state}

      {id, _} ->
        update_attempt(state.journal, id, fn row ->
          merge_running(row, %{
            "status" => "interrupted",
            "lifecycle" => "blocked",
            "reconciled" => false,
            "exit" => safe_reason(reason)
          })
        end)

        {:noreply, notify_waiters(%{state | active: Map.delete(state.active, id)}, id)}
    end
  end

  def handle_info({:await_timeout, id, tag}, state) do
    {expired, pending} =
      Enum.split_with(Map.get(state.waiters, id, []), fn {_from, ref, _timer} -> ref == tag end)

    Enum.each(expired, fn {from, _, _} -> GenServer.reply(from, {:error, :await_timeout}) end)
    {:noreply, %{state | waiters: Map.put(state.waiters, id, pending)}}
  end

  defp outcome(%{"status" => "completed"} = row), do: {:ok, row}
  defp outcome(row), do: {:error, row}

  defp notify_waiters(state, id) do
    row = get_in(Journal.snapshot(state.journal), ["attempts", id])

    if row && row["status"] != "running" do
      Enum.each(Map.get(state.waiters, id, []), fn {from, _, timer} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, outcome(row))
      end)

      %{state | waiters: Map.delete(state.waiters, id)}
    else
      state
    end
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.active, fn {_id, worker} -> Process.exit(worker.pid, :kill) end)
    {module, store, lock} = state.host_claim
    module.unlock(store, "host", lock)
  end

  defp admission(state, job_id, opts) do
    data = Journal.snapshot(state.journal)
    job = Enum.find(state.bundle.jobs, &(&1["id"] == job_id))
    attempts = Map.values(data["attempts"] || %{})
    own = Enum.filter(attempts, &(&1["job_id"] == job_id))

    cond do
      state.stopped ->
        {:error, :host_stopped}

      Environment.unresolved?(state.journal) ->
        {:error, :command_cleanup_unresolved}

      length(Map.keys(state.active)) >= state.limits["active"] ->
        {:error, :concurrency}

      is_nil(job) ->
        {:error, :unknown_job}

      length(own) >= state.limits["attempts"] ->
        {:error, :attempt_limit}

      Enum.any?(own, &unreconciled_attempt?/1) ->
        {:error, :reconciliation_required}

      true ->
        admission_dependencies(state, data, job, job_id, opts)
    end
  end

  defp unreconciled_attempt?(attempt),
    do: attempt["status"] in ["interrupted", "cancelled", "failed"] and not attempt["reconciled"]

  defp admission_dependencies(state, data, job, job_id, opts) do
    cond do
      not Enum.all?(
        ancestor_ids(state.bundle.jobs, job["prerequisites"], %{}),
        fn {id, true} -> current_verified?(data, state.bundle.jobs, id) end
      ) ->
        {:error, :prerequisites_unverified}

      unrequested_correction?(data, job_id) ->
        {:error, :conditional_not_requested}

      invalid_requalification?(data, job_id, opts) or
          stale_requalification?(data, state.bundle.jobs, opts) ->
        {:error, :invalid_requalification}

      unqualified_final?(data, job_id) ->
        {:error, :final_candidate_not_qualified}

      stale_release?(data, job_id) ->
        {:error, :stale_release_candidate}

      invalid_resume?(data, job_id, opts) ->
        {:error, :resume_not_authorized}

      true ->
        :ok
    end
  end

  defp unrequested_correction?(data, job), do: job == "H11" and not correction_requested?(data)
  defp unqualified_final?(data, job), do: job == "H08" and not final_qa?(data)
  defp stale_release?(data, job), do: job in ["H09", "H10", "H11"] and not release_current?(data)

  defp invalid_requalification?(data, job_id, opts),
    do:
      not is_nil(opts[:requalify_candidate]) and
        not requalification?(data, job_id, opts[:requalify_candidate])

  defp invalid_resume?(data, job_id, opts),
    do: opts[:resume_attempt] && not resumable?(data, opts[:resume_attempt], job_id)

  defp stale_requalification?(data, jobs, opts) do
    case opts[:requalify_candidate] do
      nil -> false
      id -> not current_verified?(data, jobs, get_in(data, ["attempts", id, "job_id"]))
    end
  end

  defp current_verified?(data, _jobs, job) do
    attempt = latest_attempt(data, job)

    not is_nil(attempt) and attempt["lifecycle"] == "verified" and
      inputs_current?(data, attempt, nil)
  end

  defp inputs_current?(data, attempt, _jobs) do
    attempt
    |> Map.get("input_refs", [])
    |> Enum.group_by(& &1["job_id"])
    |> Enum.all?(fn {job, refs} -> current_input_bundle?(data, attempt, job, refs) end)
  end

  defp current_input_bundle?(data, attempt, job, refs) do
    latest = latest_attempt(data, job)

    if requalified_feedback?(data, attempt, job, latest) do
      true
    else
      expected =
        data
        |> Map.get("artifacts", [])
        |> Enum.filter(&(&1["attempt_id"] == latest["id"] and &1["verification"] == "verified"))
        |> Enum.map(&Map.take(&1, ["attempt_id", "job_id", "path", "sha256"]))

      latest["lifecycle"] == "verified" and MapSet.new(refs) == MapSet.new(expected)
    end
  end

  # H07 consumes the earlier QA report; its deliberate H06 rerun then consumes
  # this exact H07 candidate. This single feedback edge cannot invalidate itself.
  defp requalified_feedback?(data, %{"job_id" => "H07"} = attempt, "H06", latest) do
    latest["candidate_sha256"] == submitted_candidate(data, attempt) and
      Enum.any?(
        Map.get(latest || %{}, "input_refs", []),
        &(&1["job_id"] == "H07" and &1["attempt_id"] == attempt["id"])
      )
  end

  defp requalified_feedback?(_data, _attempt, _job, _latest), do: false

  defp submitted_candidate(data, attempt) do
    data
    |> Map.get("artifacts", [])
    |> Enum.find(
      &(&1["attempt_id"] == attempt["id"] and &1["path"] == "outputs/candidate/api.py")
    )
    |> Access.get("candidate_sha256")
  end

  defp requalification?(data, "H06", id),
    do:
      get_in(data, ["attempts", id, "job_id"]) == "H07" and
        get_in(data, ["attempts", id, "lifecycle"]) == "verified" and
        latest_attempt(data, "H07")["id"] == id

  defp requalification?(_data, _job, _id), do: false

  defp resumable?(data, id, job) do
    row = get_in(data, ["attempts", id])

    row && row["job_id"] == job && row["reconciled"] && row["resume_consumed"] != true &&
      get_in(row, ["reconciliation", "action"]) == "resume"
  end

  defp correction_requested?(data) do
    latest = latest_attempt(data, "H10")

    Enum.any?(Map.get(data, "reviews", []), fn r ->
      r["verdict"] == "verified" and
        not is_nil(latest) and r["attempt_id"] == latest["id"] and
        r["receipt"]["requests_changes"] == true
    end)
  end

  defp final_qa?(data) do
    final = latest_artifact(data, "H07", "outputs/candidate/api.py")
    qa = latest_attempt(data, "H06")

    review =
      Enum.find(Enum.reverse(Map.get(data, "reviews", [])), &(&1["attempt_id"] == qa["id"]))

    not is_nil(final) and latest_verified?(data, "H07") and not is_nil(qa) and
      qa["lifecycle"] == "verified" and qa["candidate_sha256"] == final["candidate_sha256"] and
      not is_nil(review) and get_in(review, ["receipt", "candidate_verdict"]) == "passed"
  end

  defp latest_attempt(data, job) do
    ranks =
      data
      |> Map.get("artifacts", [])
      |> Enum.map(& &1["attempt_id"])
      |> Enum.with_index()
      |> Map.new()

    data
    |> Map.get("attempts", %{})
    |> Map.values()
    |> Enum.filter(&(&1["job_id"] == job))
    |> Enum.max_by(&{&1["sequence"] || 0, &1["started_at"] || 0, ranks[&1["id"]] || -1}, fn ->
      nil
    end)
  end

  defp latest_verified?(data, job), do: latest_attempt(data, job)["lifecycle"] == "verified"

  defp release_current?(data) do
    release = latest_attempt(data, "H08")
    final = latest_artifact(data, "H07", "outputs/candidate/api.py")

    final_qa?(data) and not is_nil(release) and release["lifecycle"] == "verified" and
      release["candidate_sha256"] == final["candidate_sha256"]
  end

  defp review_allowed(_data, nil, _verdict, _receipt), do: {:error, :unknown_attempt}

  defp review_allowed(data, attempt, "verified", receipt) do
    with :ok <- review_verified(data, attempt["job_id"], attempt, receipt) do
      if inputs_current?(data, attempt, nil), do: :ok, else: {:error, :stale_prerequisite_inputs}
    end
  end

  defp review_allowed(_data, _attempt, _verdict, _receipt), do: :ok

  defp review_verified(_data, "H06", _attempt, receipt) do
    if is_map(receipt) and
         receipt["candidate_verdict"] in ["passed", "needs_revision", "blocked"],
       do: :ok,
       else: {:error, :candidate_verdict_required}
  end

  defp review_verified(data, "H08", attempt, _receipt),
    do: qualified_review(final_qa?(data), data, attempt)

  defp review_verified(data, job, attempt, _receipt) when job in ["H09", "H10", "H11"],
    do: qualified_review(release_current?(data), data, attempt)

  defp review_verified(_data, _job, _attempt, _receipt), do: :ok

  defp qualified_review(qualified, data, attempt) do
    if qualified and
         attempt["candidate_sha256"] ==
           latest_artifact(data, "H07", "outputs/candidate/api.py")["candidate_sha256"],
       do: :ok,
       else: {:error, :stale_release_candidate}
  end

  defp find_input_ref(data, ref) do
    Enum.find(
      data["artifacts"] || [],
      &(Map.take(&1, ["attempt_id", "job_id", "path", "sha256"]) == ref)
    )
  end

  defp attempt_inputs(previous, bundle, job, data, opts) do
    if previous do
      Enum.map(previous["input_refs"], &find_input_ref(data, &1))
    else
      selected_artifacts(bundle, job, data, opts)
    end
  end

  defp allocate(state, job_id, opts) do
    Journal.transaction(state.journal, fn data ->
      job = Enum.find(state.bundle.jobs, &(&1["id"] == job_id))
      previous = get_in(data, ["attempts", opts[:resume_attempt]])

      inputs = attempt_inputs(previous, state.bundle, job, data, opts)

      candidate =
        inputs |> Enum.filter(&(&1["path"] == "outputs/candidate/api.py")) |> List.last()

      id = Ecto.UUID.generate()

      row = %{
        "id" => id,
        "sequence" => map_size(Map.get(data, "attempts", %{})) + 1,
        "run_id" => Keyword.get(state.opts, :run_id, "offline"),
        "job_id" => job_id,
        "actor_id" => job["actor_id"],
        "role" => job["role"],
        "session_id" => if(previous, do: previous["session_id"], else: Ecto.UUID.generate()),
        "source_sha256" => state.bundle.world_sha256,
        "input_artifacts" => Enum.map(inputs, & &1["sha256"]),
        "input_refs" =>
          Enum.map(inputs, &Map.take(&1, ["attempt_id", "job_id", "path", "sha256"])),
        "candidate_sha256" =>
          if(candidate, do: Artifacts.candidate_digest(candidate_records(inputs)), else: nil),
        "status" => "running",
        "lifecycle" => "running",
        "started_at" => System.system_time(:millisecond),
        "resume_attempt" => opts[:resume_attempt],
        "workspace_id" => if(previous, do: previous["workspace_id"] || previous["id"], else: id),
        "workspace_retained" => true,
        "partial_outputs" =>
          "Retained in workspace; unsubmitted files are not verified immutable handoffs.",
        "reconciled" => false
      }

      attempts = Map.put(Map.get(data, "attempts", %{}), id, row)

      attempts =
        if previous,
          do: Map.update!(attempts, previous["id"], &Map.put(&1, "resume_consumed", true)),
          else: attempts

      occurrences = Map.get(data, "occurrences", %{})

      occurrence =
        Map.get(occurrences, job_id, %{
          "started_at" => row["started_at"],
          "requests" => 0,
          "tools" => 0,
          "tool_rounds" => 0,
          "last_tool_request" => nil
        })

      {:ok, {:ok, row},
       data
       |> Map.put("attempts", attempts)
       |> Map.put("occurrences", Map.put(occurrences, job_id, occurrence))}
    end)
  end

  defp selected_artifacts(bundle, job, data, opts) do
    inputs = prerequisite_artifacts(bundle, job, data)

    extra =
      if opts[:requalify_candidate],
        do:
          Enum.filter(
            data["artifacts"] || [],
            &(&1["attempt_id"] == opts[:requalify_candidate] and &1["verification"] == "verified")
          ),
        else: []

    inputs ++ extra
  end

  defp prerequisite_artifacts(bundle, job, data) do
    ancestors = ancestor_ids(bundle.jobs, job["prerequisites"], %{})

    published =
      Map.get(data, "artifacts", [])
      |> Enum.filter(
        &(&1["verification"] == "verified" and Map.has_key?(ancestors, &1["job_id"]))
      )

    latest_attempts = Map.new(published, &{&1["job_id"], &1["attempt_id"]})
    Enum.filter(published, &(&1["attempt_id"] == latest_attempts[&1["job_id"]]))
  end

  @spec ancestor_ids([map()], [String.t()], %{String.t() => true}) :: %{String.t() => true}
  defp ancestor_ids(_jobs, [], seen), do: seen

  defp ancestor_ids(jobs, [id | rest], seen) do
    if Map.has_key?(seen, id),
      do: ancestor_ids(jobs, rest, seen),
      else:
        ancestor_ids(
          jobs,
          rest ++ Enum.find(jobs, &(&1["id"] == id))["prerequisites"],
          Map.put(seen, id, true)
        )
  end

  defp execute(parent, state, attempt, opts) do
    result =
      try do
        data = Journal.snapshot(state.journal)
        job = Enum.find(state.bundle.jobs, &(&1["id"] == attempt["job_id"]))

        inputs =
          Enum.map(attempt["input_refs"], fn ref ->
            Enum.find(
              data["artifacts"] || [],
              &(Map.take(&1, ["attempt_id", "job_id", "path", "sha256"]) == ref)
            )
          end)

        root = Path.join(Keyword.fetch!(state.opts, :workspace_root), attempt["workspace_id"])

        with {:ok, workspace} <-
               Workspace.prepare(state.bundle, job["id"], root, inputs,
                 resume: not is_nil(opts[:resume_attempt])
               ),
             workspace <- command_workspace(workspace, state, attempt),
             :ok <-
               if(opts[:resume_attempt], do: :ok, else: install_candidate(workspace, inputs)),
             {:ok, provider} <- provider(state, attempt),
             {:ok, entries} <- resumed_entries(state, attempt),
             {:ok, session, guardian} <-
               owned_session(parent, state, attempt, workspace, provider, entries) do
          try do
            timeout = remaining_ms(state, attempt)

            prompt =
              if opts[:resume_attempt],
                do:
                  workspace.prompt <>
                    "\nExplicitly resumed after recorded reconciliation. Inspect retained work before continuing.",
                else: workspace.prompt

            case Session.await(session, prompt, timeout: timeout) do
              {:ok, result} -> finish(state, attempt, workspace, result)
              error -> error
            end
          after
            terminate_session(session, Keyword.get(state.opts, :supervisor, Lemieux.Supervisor))
            Process.exit(guardian, :kill)
          end
        end
      rescue
        _error -> {:error, :host_execution_failed}
      catch
        :exit, reason -> {:error, {:host_exit, reason}}
      end

    send(parent, {:attempt_result, attempt["id"], result})
  end

  defp provider(state, attempt) do
    value =
      case Keyword.get(state.opts, :provider_factory) do
        fun when is_function(fun, 1) -> fun.(attempt)
        _ -> Keyword.get(state.opts, :provider)
      end

    provider =
      case value do
        {:ok, provider} -> provider
        provider -> provider
      end

    cond do
      is_nil(provider) -> {:error, :provider_required}
      Keyword.get(state.opts, :profile) == "offline_rehearsal" -> {:ok, provider}
      Lemieux.Ixway.connection(provider) != nil -> {:ok, provider}
      true -> {:error, :native_ixway_required}
    end
  end

  defp start_session(state, attempt, workspace, provider, entries) do
    tools = [
      Lemieux.Tools.Read,
      Lemieux.Tools.Write,
      Lemieux.Tools.Edit,
      Ixway.Demo.Observed.Command
    ]

    Lemieux.start_session(
      id: attempt["session_id"],
      provider: provider,
      model: Keyword.fetch!(state.opts, :model),
      store: Store.new(Path.join(Keyword.fetch!(state.opts, :private_root), "transcripts")),
      entries: entries,
      supervisor: Keyword.get(state.opts, :supervisor, Lemieux.Supervisor),
      cwd: workspace.root,
      environment: workspace.environment,
      tools: tools,
      host_tools: [],
      mcp_servers: [],
      hooks: [
        prepare_next_turn: fn request, _ ->
          case count(state, attempt, "requests", state.limits["requests"]) do
            :ok -> {:ok, request}
            {:error, reason} -> {:deny, inspect(reason)}
          end
        end,
        before_tool_call: fn _call, _ ->
          case count(state, attempt, "tools", state.limits["tools"]) do
            :ok -> :allow
            {:error, reason} -> {:deny, inspect(reason)}
          end
        end
      ],
      params: [max_tokens: state.limits["output_tokens"]],
      max_turns: state.limits["tool_rounds"],
      max_requests: state.limits["requests"],
      auto_compaction: false,
      compact_at: nil,
      provider_retry: false,
      provider_limiter: nil,
      tool_timeout_ms: min(remaining_ms(state, attempt), 30_000),
      tool_output_bytes: 32_768,
      correlation_ids: %{observed_attempt_id: attempt["id"], observed_job_id: attempt["job_id"]}
    )
  end

  defp resumed_entries(_state, %{"resume_attempt" => nil}), do: {:ok, []}

  defp resumed_entries(state, attempt) do
    Store.new(Path.join(Keyword.fetch!(state.opts, :private_root), "transcripts"))
    |> Lemieux.Store.read(attempt["session_id"])
  end

  defp finish(state, attempt, workspace, result) do
    reason = Map.get(result, :reason, Map.get(result, :stop_reason))

    if reason in [:stop, :end_turn] and is_nil(Map.get(result, :error)) do
      submit_finished(state, attempt, workspace)
    else
      {:error, {:incomplete_session, reason}}
    end
  end

  defp submit_finished(state, attempt, workspace) do
    case Artifacts.submit(
           state.journal,
           Keyword.fetch!(state.opts, :private_root),
           attempt,
           workspace.root,
           workspace.job["deliverables"]
         ) do
      {:ok, records} ->
        update_attempt(
          state.journal,
          attempt["id"],
          fn row ->
            merge_running(row, %{
              "status" => "completed",
              "lifecycle" => "submitted",
              "completed_at" => System.system_time(:millisecond)
            })
          end
        )

        {:ok, records}

      error ->
        error
    end
  end

  defp count(state, attempt, field, limit) do
    Journal.transaction(state.journal, fn data ->
      count_occurrence(data, state, attempt, field, limit)
    end)
  end

  defp new_tool_round?(field, occurrence),
    do: field == "tools" and occurrence["last_tool_request"] != occurrence["requests"]

  defp count_occurrence(data, state, attempt, field, limit) do
    occurrence = get_in(data, ["occurrences", attempt["job_id"]])

    cond do
      Enum.any?(
        Map.values(Map.get(data, "command_ownership", %{})),
        &(&1["status"] != "confirmed")
      ) ->
        {:error, :command_cleanup_unresolved}

      System.system_time(:millisecond) - occurrence["started_at"] >= state.limits["job_wall_ms"] ->
        {:error, :occurrence_deadline}

      occurrence[field] >= limit ->
        {:error, {:occurrence_limit, field}}

      new_tool_round?(field, occurrence) and
          occurrence["tool_rounds"] >= state.limits["tool_rounds"] ->
        {:error, :tool_rounds}

      true ->
        occurrence = advance_tool_round(occurrence, field)

        occurrence = Map.put(occurrence, field, occurrence[field] + 1)
        {:ok, :ok, put_in(data, ["occurrences", attempt["job_id"]], occurrence)}
    end
  end

  defp advance_tool_round(occurrence, field) do
    if new_tool_round?(field, occurrence),
      do:
        Map.merge(occurrence, %{
          "last_tool_request" => occurrence["requests"],
          "tool_rounds" => occurrence["tool_rounds"] + 1
        }),
      else: occurrence
  end

  defp command_workspace(workspace, state, attempt) do
    {Environment, environment} = workspace.environment

    lifecycle = %{
      journal: state.journal,
      attempt_id: attempt["id"],
      session_id: attempt["session_id"],
      run_id: attempt["run_id"],
      private_root: Keyword.fetch!(state.opts, :private_root)
    }

    options =
      environment.options
      |> Keyword.merge(Keyword.take(Keyword.get(state.opts, :container, []), [:docker_host]))
      |> Keyword.put(:lifecycle, lifecycle)

    %{workspace | environment: {Environment, Map.put(environment, :options, options)}}
  end

  defp remaining_ms(state, attempt) do
    occurrence = get_in(Journal.snapshot(state.journal), ["occurrences", attempt["job_id"]])

    max(
      state.limits["job_wall_ms"] - (System.system_time(:millisecond) - occurrence["started_at"]),
      1
    )
  end

  defp merge_running(%{"status" => "running"} = row, changes), do: Map.merge(row, changes)
  defp merge_running(row, _changes), do: row

  defp update_attempt(journal, id, fun) do
    Journal.transaction(journal, fn data -> {:ok, :ok, update_in(data, ["attempts", id], fun)} end)
  end

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({reason, _}) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_), do: "execution_failed_details_in_private_transcript"

  defp latest_artifact(data, job, path),
    do:
      data
      |> Map.get("artifacts", [])
      |> Enum.filter(
        &(&1["job_id"] == job and &1["path"] == path and &1["verification"] == "verified")
      )
      |> List.last()

  defp install_candidate(%{job: %{"id" => job}} = workspace, artifacts)
       when job in ["H06", "H07"] do
    records = candidate_records(artifacts)

    if length(records) == 2,
      do: install_candidate_records(workspace, records),
      else: {:error, :candidate_bundle_incomplete}
  end

  defp install_candidate(_workspace, _artifacts), do: :ok

  defp install_candidate_records(workspace, records) do
    installs =
      if workspace.job["id"] == "H07",
        do: records,
        else: Enum.filter(records, &(&1["path"] == "outputs/candidate/api.py"))

    Enum.reduce_while(installs, :ok, &install_record(workspace, &1, &2))
  end

  defp install_record(workspace, record, :ok) do
    target =
      if record["path"] == "outputs/candidate/api.py",
        do: "harbor/api.py",
        else: "harbor/tests/test_controls.py"

    case install_candidate_file(workspace, record, target) do
      :ok -> {:cont, :ok}
      error -> {:halt, error}
    end
  end

  defp candidate_records(artifacts) do
    case Enum.filter(artifacts, &(&1["path"] == "outputs/candidate/api.py")) |> List.last() do
      nil ->
        []

      api ->
        Enum.filter(
          artifacts,
          &(&1["attempt_id"] == api["attempt_id"] and
              &1["path"] in ["outputs/candidate/api.py", "outputs/candidate/test_controls.py"])
        )
    end
  end

  # The relative target is one of two host literals in a fresh prepared workspace; private candidate
  # bytes are hash-verified before installation. Resume never calls this function.
  # sobelow_skip ["Traversal.FileModule"]
  defp install_candidate_file(workspace, record, relative) do
    target = Path.join(workspace.root, relative)
    File.mkdir_p!(Path.dirname(target))
    if File.exists?(target), do: File.chmod!(target, 0o600)

    with {:ok, bytes} <- File.read(record["private_path"]),
         true <- Contracts.sha(bytes) == record["sha256"],
         :ok <- File.write(target, bytes) do
      File.chmod(target, if(workspace.job["role"] == "engineering", do: 0o600, else: 0o400))
    else
      _ -> {:error, :candidate_corrupt}
    end
  end

  defp owned_session(host, state, attempt, workspace, provider, entries) do
    worker = self()
    tag = make_ref()

    guardian =
      spawn(fn ->
        host_ref = Process.monitor(host)
        worker_ref = Process.monitor(worker)

        case start_session(state, attempt, workspace, provider, entries) do
          {:ok, session} ->
            session_ref = Process.monitor(session)
            send(worker, {tag, {:ok, session, self()}})

            receive do
              {:DOWN, ^host_ref, :process, _, _} ->
                terminate_session(
                  session,
                  Keyword.get(state.opts, :supervisor, Lemieux.Supervisor)
                )

              {:DOWN, ^worker_ref, :process, _, _} ->
                terminate_session(
                  session,
                  Keyword.get(state.opts, :supervisor, Lemieux.Supervisor)
                )

              {:DOWN, ^session_ref, :process, _, _} ->
                :ok
            after
              remaining_ms(state, attempt) ->
                terminate_session(
                  session,
                  Keyword.get(state.opts, :supervisor, Lemieux.Supervisor)
                )

                Process.exit(worker, :kill)
            end

          error ->
            send(worker, {tag, error})
        end
      end)

    ref = Process.monitor(guardian)

    receive do
      {^tag, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, _, reason} ->
        {:error, {:guardian_failed, reason}}
    end
  end

  defp terminate_session(session, supervisor) do
    DynamicSupervisor.terminate_child(Lemieux.Supervisor.session_supervisor(supervisor), session)
  catch
    :exit, _ -> :ok
  end
end
