defmodule Ixway.Operator.Operations do
  @moduledoc """
  Allowlisted, durable instance administration jobs.

  This is deliberately not a shell or an argv bridge. Each operation has a
  typed input contract, a server-side confirmation rule, a single-flight lock,
  and a bounded structured result. Mix tasks delegate to the same underlying
  application APIs where both surfaces exist; release and filesystem-writing
  developer tasks are intentionally absent.
  """

  import Ecto.Query

  alias Ixway.Access
  alias Ixway.Accounts.Scope
  alias Ixway.Audit
  alias Ixway.Catalogue.Cache
  alias Ixway.Gateway.CapabilityProbe
  alias Ixway.Intel
  alias Ixway.Intel.{Clustering, Eval, Worker}
  alias Ixway.Latency.Trainer
  alias Ixway.Observe.{Chain, Derive, Extract, Rollups, Spend, ToolCalls}
  alias Ixway.Operator.{Operation, OperationWorker}
  alias Ixway.Pricing.{Refresh, Seeder}
  alias Ixway.Repo

  @topic "ixway:operator:operations"
  @enqueue_chunk 4_000
  @max_result_items 200
  @digest_backfill_limit 1_000_000

  @definitions [
    %{
      kind: "extract",
      title: "Extract insights",
      description: "Enqueue eligible turn/tool labels or settled-session summaries.",
      risk: :spend,
      lock: "extract",
      fields: [:limit, :sessions, :dry_run]
    },
    %{
      kind: "intel_backfill",
      title: "Backfill fingerprints",
      description:
        "Enqueue missing fingerprints and optionally re-cluster the current generation.",
      risk: :background,
      lock: "intel",
      fields: [:limit, :cluster, :dry_run]
    },
    %{
      kind: "reingest",
      title: "Re-derive requests",
      description:
        "Enqueue an explicit safe scope on the derivation queue; no rewalk or accretion reset.",
      risk: :mutation,
      lock: "derive-repair",
      fields: [:scope, :value, :limit, :dry_run]
    },
    %{
      kind: "audit",
      title: "Audit recorded traffic",
      description:
        "Run observation, billing, shaping, and execution invariants against live rows.",
      risk: :read,
      lock: "audit",
      fields: [:since]
    },
    %{
      kind: "verify_chain",
      title: "Verify ledger chain",
      description: "Verify tamper-evident request chains without marking any row unverifiable.",
      risk: :read,
      lock: "verify-chain",
      fields: [:since, :chain_id]
    },
    %{
      kind: "pricing_seed",
      title: "Refresh provider pricing",
      description:
        "Review catalog changes, retire unsupported prices, and reload explicit flat rates.",
      risk: :mutation,
      lock: "pricing",
      fields: [:dry_run]
    },
    %{
      kind: "probe_capabilities",
      title: "Probe local capabilities",
      description: "Ask supported local engines what their installed models can serve.",
      risk: :network,
      lock: "capability-probe",
      fields: []
    },
    %{
      kind: "latency_eval",
      title: "Evaluate latency models",
      description: "Train held-out latency candidates and activate only strict winners.",
      risk: :background,
      lock: "latency-training",
      fields: []
    },
    %{
      kind: "intel_eval",
      title: "Evaluate local intelligence",
      description: "Run the session-split held-out classification report.",
      risk: :read,
      lock: "intel-eval",
      fields: []
    },
    %{
      kind: "rollups_rebuild",
      title: "Rebuild rollups",
      description: "Re-derive ledger and spend rollups from authoritative request rows.",
      risk: :mutation,
      lock: "rollup-repair",
      fields: []
    },
    %{
      kind: "tool_call_digests",
      title: "Backfill tool-call digests",
      description:
        "Fill missing tool input/result digests from retained content; nothing else is rewritten.",
      risk: :mutation,
      lock: "tool-call-digests",
      fields: [:limit, :dry_run]
    }
  ]

  @doc "Returns the PubSub topic for operation status changes."
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Lists the administrative operations available for review before scheduling."
  @spec definitions() :: [map()]
  def definitions do
    definitions =
      Enum.map(
        @definitions,
        &Map.put(&1, :managed_locked, Ixway.ManagedPolicy.operation_write(&1.kind) != :ok)
      )

    if Ixway.ManagedPolicy.customer_settings_only?(),
      do: Enum.reject(definitions, & &1.managed_locked),
      else: definitions
  end

  @doc "Returns recent operations in reverse submission order up to the requested limit."
  @spec list(pos_integer()) :: [Operation.t()]
  def list(limit \\ 30) do
    query = from o in Operation, order_by: [desc: o.inserted_at], limit: ^limit

    if Ixway.ManagedPolicy.customer_settings_only?() do
      kinds = Enum.map(definitions(), & &1.kind)
      Repo.all(from o in query, where: o.kind in ^kinds)
    else
      Repo.all(query)
    end
  end

  @spec request(String.t(), map(), binary() | nil, String.t()) ::
          {:ok, Operation.t()} | {:error, :unknown_operation | :confirmation_required | term()}
  @spec request(Scope.t(), String.t(), map(), String.t()) ::
          {:ok, Operation.t()} | {:error, term()}
  def request(kind, params, actor_id \\ nil, source \\ "internal")

  def request(%Scope{} = scope, kind, params, source) do
    result =
      Repo.transaction(fn ->
        Access.lock!()

        with :ok <- authorize(scope, kind),
             %Scope{} = current <- Access.current(scope),
             {:ok, operation} <- do_request(kind, params, current.actor_id, source, current),
             do: operation,
             else: (error -> Repo.rollback(error))
      end)

    response =
      case result do
        {:ok, operation} -> {:ok, operation}
        {:error, error} -> error
      end

    audit_request(scope, response)
    response
  end

  @doc "Trusted system operation request; external callers pass a scope."
  def request(kind, params, actor_id, source) when is_binary(kind),
    do: do_request(kind, params, actor_id, source, nil)

  @doc """
  The capabilities that may request and run an operation: any one of them
  suffices. Refresh provider pricing only appends effective-dated catalogue
  rows, so the pricing capability may run it too; everything else is maintenance.
  """
  @spec actions(kind :: String.t()) :: [atom()]
  def actions("pricing_seed"), do: [:maintenance_run, :configure_pricing]
  def actions(_kind), do: [:maintenance_run]

  defp authorize(scope, kind) do
    if Enum.any?(actions(kind), &(Access.authorize(scope, &1) == :ok)),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp allowed?(scope, kind), do: Enum.any?(actions(kind), &Access.allowed?(scope, &1))

  defp audit_request(scope, result) do
    operation =
      case result do
        {:ok, %Operation{} = operation} -> operation
        _ -> nil
      end

    audit = fn ->
      Access.audit(
        scope,
        :maintenance_request,
        operation && operation.id,
        if(operation, do: :allowed, else: :denied)
      )
    end

    if operation,
      do: Ixway.Commands.after_commit(audit),
      else: Ixway.Commands.after_response(audit)
  end

  defp do_request(kind, params, actor_id, source, scope) do
    with %{} = definition <- definition(kind),
         :ok <- Ixway.ManagedPolicy.operation_write(kind),
         :ok <- confirmed(definition, params),
         {:ok, normalized} <- normalize(kind, params) do
      operation =
        Operation.changeset(%Operation{}, %{
          kind: kind,
          lock_key: definition.lock,
          status: "queued",
          params:
            normalized
            |> Map.put("source", source)
            |> Map.merge(authority_metadata(scope))
            |> Map.merge(origin_metadata(Ixway.Commands.origin())),
          requested_by_id: if(scope && scope.actor_type == :service, do: nil, else: actor_id)
        })

      case insert_operation_and_job(operation) do
        {:ok, operation} -> {:ok, broadcast(operation)}
        {:error, reason} -> {:error, reason}
      end
    else
      nil -> {:error, :unknown_operation}
      {:error, _reason} = error -> error
    end
  end

  defp authority_metadata(nil), do: %{"authority_actor_type" => "system"}

  defp authority_metadata(scope),
    do: %{
      "authority_actor_type" => to_string(scope.actor_type),
      "authority_actor_id" => scope.actor_id,
      "authority_session_id" => scope.auth_session_id,
      "authority_access_version" => scope.access_version
    }

  # The applying control-MCP plan, read from the requesting process, never
  # from the caller's params (which `normalize/2` reduces to typed fields).
  # The job runs later in another process, so it re-establishes the origin
  # from these after checking them against the plan (`with_origin/2`).
  defp origin_metadata(%{plan_id: plan_id, token_id: token_id}),
    do: %{"plan_id" => plan_id, "plan_token_id" => token_id}

  defp origin_metadata(_origin), do: %{}

  defp insert_operation_and_job(changeset) do
    Repo.transaction(fn ->
      with {:ok, operation} <- Repo.insert(changeset),
           {:ok, _job} <-
             Oban.insert(OperationWorker.new(%{"operation_id" => operation.id})) do
        operation
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @doc false
  @spec perform(Ecto.UUID.t()) :: :ok | {:error, :cancelled | :not_found}
  def perform(operation_id) do
    case claim(operation_id) do
      {:ok, operation} ->
        outcome =
          if Ixway.ManagedPolicy.operation_write(operation.kind) == :ok and
               execution_authorized?(operation.kind, operation),
             do:
               with_origin(operation, fn -> safely_execute(operation.kind, operation.params) end),
             else:
               {:error,
                %{
                  "code" => "authority_revoked",
                  "message" => "The requester's authority is no longer valid."
                }}

        settle(operation, outcome)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An operation an applied plan queued records its change-log rows against
  # that plan, as the plan's own writes do. The ids are checked, not trusted:
  # the plan must exist, be applied, have been proposed by that token and
  # approved by the person who requested the operation. Anything else fails
  # the operation rather than attributing its changes to a plan.
  defp with_origin(%Operation{params: %{"plan_id" => plan_id} = params} = operation, fun) do
    if plan_origin?(plan_id, params["plan_token_id"], operation.requested_by_id),
      do: Ixway.Commands.with_origin(%{plan_id: plan_id, token_id: params["plan_token_id"]}, fun),
      else:
        {:error,
         %{
           "code" => "origin_invalid",
           "message" => "The plan that requested this operation could not be confirmed."
         }}
  end

  defp with_origin(_operation, fun), do: fun.()

  defp plan_origin?(plan_id, token_id, requester)
       when is_binary(plan_id) and is_binary(token_id) and is_binary(requester) do
    with {:ok, plan_id} <- Ecto.UUID.cast(plan_id),
         {:ok, token_id} <- Ecto.UUID.cast(token_id) do
      Repo.exists?(
        from p in Ixway.Admin.Plan,
          where:
            p.id == ^plan_id and p.token_id == ^token_id and p.status == "applied" and
              p.decided_by_id == ^requester
      )
    else
      :error -> false
    end
  end

  defp plan_origin?(_plan_id, _token_id, _requester), do: false

  defp execution_authorized?(_kind, %{params: %{"authority_actor_type" => "system"}}),
    do: true

  defp execution_authorized?(kind, %{
         params: %{
           "authority_actor_type" => "service",
           "authority_actor_id" => id,
           "authority_access_version" => revision
         }
       }) do
    is_integer(revision) and
      allowed?(%Scope{actor_type: :service, actor_id: id, access_version: revision}, kind)
  end

  defp execution_authorized?(kind, %{requested_by_id: id, params: params}) when is_binary(id) do
    scope = Access.scope(%{id: id, auth_session_id: params["authority_session_id"]})
    allowed?(scope, kind)
  end

  defp execution_authorized?(_kind, _operation), do: false

  @doc "Cancels a queued operation atomically and broadcasts the resulting state."
  @spec cancel(Ecto.UUID.t()) :: {:ok, Operation.t()} | {:error, :not_cancellable}
  def cancel(operation_id) do
    now = DateTime.utc_now(:second)

    {count, _rows} =
      Repo.update_all(
        from(o in Operation, where: o.id == ^operation_id and o.status == "queued"),
        set: [status: "cancelled", finished_at: now, updated_at: now]
      )

    if count == 1 do
      operation = Repo.get!(Operation, operation_id)
      broadcast(operation)
      {:ok, operation}
    else
      {:error, :not_cancellable}
    end
  end

  @doc "Rechecks maintenance authority and audits the outcome of the cancellation request."
  @spec cancel(scope :: Scope.t(), operation_id :: Ecto.UUID.t()) ::
          {:ok, Operation.t()} | {:error, atom()}
  def cancel(scope, operation_id) do
    result = Access.with_authority(scope, :maintenance_run, nil, fn -> cancel(operation_id) end)

    audit = fn ->
      Access.audit(
        scope,
        :maintenance_cancel,
        operation_id,
        if(match?({:ok, _}, result), do: :allowed, else: :denied)
      )
    end

    if match?({:ok, _}, result),
      do: Ixway.Commands.after_commit(audit),
      else: Ixway.Commands.after_response(audit)

    result
  end

  @doc """
  Release an abandoned single-flight claim after the operator has verified
  the executor stopped. A discarded Oban row alone cannot prove that a long
  operation stopped. Its side effects may already have committed.
  """
  @spec confirm_worker_stopped(Scope.t(), Ecto.UUID.t()) ::
          {:ok, Operation.t()} | {:error, atom()}
  def confirm_worker_stopped(scope, id) do
    Ixway.Commands.run(
      scope,
      &Access.allowed?(&1, :maintenance_run),
      fn -> fail_abandoned(id) end,
      fn -> {:error, :forbidden} end,
      %{action: :maintenance_reconcile, resource: id}
    )
  end

  defp fail_abandoned(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         operation = from(o in Operation, where: o.id == ^uuid and o.status == "running"),
         live =
           from(j in Oban.Job,
             where:
               j.worker == ^Oban.Worker.to_string(OperationWorker) and
                 j.args["operation_id"] == ^uuid and
                 j.state not in ~w(cancelled discarded completed)
           ),
         now = DateTime.utc_now(:second),
         {1, [failed]} <-
           Repo.update_all(from(o in operation, where: not exists(subquery(live)), select: o),
             set: [
               status: "failed",
               error_code: "worker_outcome_unknown",
               finished_at: now,
               updated_at: now
             ]
           ) do
      {:ok, broadcast(failed)}
    else
      _ -> {:error, :not_cancellable}
    end
  end

  defp definition(kind), do: Enum.find(@definitions, &(&1.kind == kind))

  defp confirmed(%{risk: risk, kind: kind}, params) when risk in [:spend, :mutation, :network] do
    if params["confirmation"] == kind or params[:confirmation] == kind,
      do: :ok,
      else: {:error, :confirmation_required}
  end

  defp confirmed(_definition, _params), do: :ok

  defp normalize("extract", params) do
    with {:ok, limit} <- optional_positive(params, "limit"),
         {:ok, sessions} <- boolean(params, "sessions"),
         {:ok, dry_run} <- boolean(params, "dry_run") do
      {:ok, %{"limit" => limit, "sessions" => sessions, "dry_run" => dry_run}}
    end
  end

  defp normalize("intel_backfill", params) do
    with {:ok, limit} <- optional_positive(params, "limit"),
         {:ok, cluster} <- boolean(params, "cluster"),
         {:ok, dry_run} <- boolean(params, "dry_run") do
      {:ok, %{"limit" => limit, "cluster" => cluster, "dry_run" => dry_run}}
    end
  end

  defp normalize("reingest", params) do
    scope = value(params, "scope") || "undelivered"

    with true <- scope in ~w(undelivered stale since session request),
         {:ok, limit} <- optional_positive(params, "limit"),
         {:ok, dry_run} <- boolean(params, "dry_run"),
         :ok <- validate_scope_value(scope, value(params, "value")) do
      {:ok,
       %{
         "scope" => scope,
         "value" => blank_to_nil(value(params, "value")),
         "limit" => limit,
         "dry_run" => dry_run
       }}
    else
      _invalid -> {:error, :invalid_params}
    end
  end

  defp normalize(kind, params) when kind in ~w(audit verify_chain) do
    with {:ok, since} <- optional_datetime(value(params, "since")) do
      {:ok,
       %{
         "since" => since && DateTime.to_iso8601(since),
         "chain_id" => blank_to_nil(value(params, "chain_id"))
       }}
    end
  end

  defp normalize("tool_call_digests", params) do
    with {:ok, limit} <- optional_positive(params, "limit"),
         {:ok, dry_run} <- boolean(params, "dry_run") do
      {:ok, %{"limit" => limit, "dry_run" => dry_run}}
    end
  end

  defp normalize("pricing_seed", params) do
    with {:ok, dry_run} <- boolean(params, "dry_run"), do: {:ok, %{"dry_run" => dry_run}}
  end

  defp normalize(_kind, _params), do: {:ok, %{}}

  # The person a seed's change-log row names: the human who requested it.
  defp seed_actor(%{"authority_actor_type" => "human", "authority_actor_id" => id})
       when is_binary(id),
       do: id

  defp seed_actor(_params), do: nil

  defp safely_execute(kind, params) do
    execute(kind, params)
  rescue
    exception ->
      {:error, %{"code" => exception_code(exception), "message" => "operation failed"}}
  catch
    kind, _reason -> {:error, %{"code" => "#{kind}_failure", "message" => "operation failed"}}
  end

  defp execute("extract", params) do
    with {:ok, _backend} <- Extract.configured_backend(),
         :ok <- session_tier_enabled(params),
         :ok <- Extract.probe() do
      extract(params)
    else
      :off ->
        {:error, %{"code" => "extraction_off", "message" => "extraction is off"}}

      :session_tier_off ->
        {:error, %{"code" => "session_tier_off", "message" => "session extraction is off"}}

      {:error, _reason} ->
        {:error,
         %{"code" => "backend_unreachable", "message" => "extraction backend unreachable"}}
    end
  end

  defp execute("intel_backfill", params), do: intel_backfill(params)

  defp execute("reingest", params) do
    ids = reingest_ids(params)

    unless params["dry_run"] do
      Enum.each(ids, &Derive.enqueue/1)
    end

    {:ok,
     %{
       "requests" => length(ids),
       "enqueued" => if(params["dry_run"], do: 0, else: length(ids)),
       "scope" => params["scope"],
       "dry_run" => params["dry_run"]
     }}
  end

  defp execute("audit", params) do
    findings = Audit.findings(parse_datetime(params["since"]))

    items =
      findings
      |> Enum.flat_map(fn {check, found} ->
        Enum.map(found, &%{"check" => check, "detail" => &1})
      end)

    {:ok, bounded_items(items, "findings")}
  end

  defp execute("tool_call_digests", params) do
    result =
      ToolCalls.backfill_digests(params["limit"] || @digest_backfill_limit, params["dry_run"])

    {:ok,
     %{
       "visited" => result.visited,
       "inputs" => result.inputs,
       "results" => result.results,
       "dry_run" => params["dry_run"]
     }}
  end

  defp execute("verify_chain", params) do
    report =
      Chain.verify(chain_id: params["chain_id"], since: parse_datetime(params["since"]))

    {:ok,
     %{
       "ok" => report.ok?,
       "rows" => report.rows,
       "chains" => length(report.chains),
       "unverifiable" => length(report.unverifiable),
       "findings" =>
         Enum.take(
           Enum.map(report.findings, fn finding ->
             %{
               "chain_id" => to_string(finding.chain_id),
               "sequence" => finding.seq,
               "kind" => to_string(finding.kind),
               "detail" => finding.detail
             }
           end),
           @max_result_items
         )
     }}
  end

  defp execute("pricing_seed", params) do
    automatic? = params["source"] == "automatic_catalogue"
    sync = if automatic?, do: Cache.refresh(), else: :ok
    revision = if automatic?, do: Refresh.revision()

    result =
      with :ok <- sync,
           do:
             Seeder.run(
               catalogue_revision: revision,
               dry_run: params["dry_run"] || false,
               source: params["source"] || "internal",
               actor_id: seed_actor(params)
             )

    case result do
      {:ok, facts} ->
        {skipped, counts} = Map.pop(facts, :skipped)
        {loaded, counts} = Map.pop(counts, :loaded_with, [])

        {:ok,
         counts
         |> stringify_map()
         |> Map.put("catalogue_revision", revision)
         |> Map.put("dry_run", params["dry_run"] || false)
         |> Map.put("skipped_count", length(skipped))
         |> Map.put("skipped", Enum.take(skipped, @max_result_items))
         |> Map.put("loaded_with_count", length(loaded))
         |> Map.put("loaded_with", Enum.take(loaded, @max_result_items))}

      {:error, _reason} ->
        {:error, %{"code" => "pricing_seed_failed", "message" => "pricing refresh failed"}}
    end
  end

  defp execute("probe_capabilities", _params), do: CapabilityProbe.run()

  defp execute("latency_eval", _params) do
    results =
      Enum.map(Trainer.train_all(), fn
        {backend, {:ok, evaluation}} ->
          %{
            "backend" => backend,
            "status" => if(evaluation.accepted, do: "active", else: "rejected"),
            "learned_mape" => evaluation.learned_mape,
            "analytic_mape" => evaluation.analytic_mape,
            "train_samples" => evaluation.train_samples,
            "test_samples" => evaluation.test_samples
          }

        {backend, {:error, {:corpus_too_small, train, test}}} ->
          %{"backend" => backend, "status" => "insufficient", "train" => train, "test" => test}

        {backend, {:error, _reason}} ->
          %{"backend" => backend, "status" => "failed"}
      end)

    {:ok, bounded_items(results, "backends")}
  end

  defp execute("intel_eval", _params) do
    case Eval.holdout(Intel.generation()) do
      {:ok, report} ->
        {:ok,
         %{
           "train" => report.train,
           "test" => report.test,
           "shared_dropped" => report.shared_dropped,
           "threshold" => report.threshold,
           "coverage" => report.coverage,
           "activity_accuracy" => report.activity_accuracy,
           "domain_accuracy" => report.domain_accuracy
         }}

      {:error, :unconfigured} ->
        {:error, %{"code" => "intel_off", "message" => "local intelligence is off"}}

      {:error, {:corpus_too_small, train, test}} ->
        {:ok, %{"status" => "insufficient", "train" => train, "test" => test}}
    end
  end

  defp execute("rollups_rebuild", _params) do
    :ok = Rollups.rebuild()
    :ok = Spend.rebuild()
    {:ok, %{"rebuilt" => true}}
  end

  defp extract(%{"sessions" => true, "dry_run" => true}) do
    settled = Extract.settled_session_count()

    {:ok,
     %{
       "settled_sessions" => settled,
       "unlabeled_digests" => Extract.unlabeled_session_digest_count(),
       "enqueued" => 0
     }}
  end

  defp extract(%{"sessions" => true, "limit" => limit} = params) do
    count = Extract.backfill_sessions(limit, extraction_authority(params))
    {:ok, %{"sessions_enqueued" => count}}
  end

  defp extract(%{"dry_run" => true}) do
    {:ok,
     %{
       "eligible_turns" => Extract.eligible_count(),
       "selected_calls" => Extract.selected_call_count(),
       "enqueued" => 0
     }}
  end

  defp extract(%{"limit" => limit} = params) do
    authority = extraction_authority(params)
    turns = Extract.backfill(limit, authority)
    calls = Extract.backfill_calls(limit, authority)
    {:ok, %{"turns_enqueued" => turns, "calls_enqueued" => calls}}
  end

  defp extraction_authority(params),
    do:
      Map.take(
        params,
        ~w(authority_actor_type authority_actor_id authority_session_id authority_access_version)
      )

  defp session_tier_enabled(%{"sessions" => true}) do
    if Extract.session_tier?(), do: :ok, else: :session_tier_off
  end

  defp session_tier_enabled(_params), do: :ok

  defp intel_backfill(params) do
    if Intel.configured?() do
      generation = Intel.generation()
      all_ids = Intel.unfingerprinted_turn_ids(generation)
      ids = if params["limit"], do: Enum.take(all_ids, params["limit"]), else: all_ids

      unless params["dry_run"] do
        ids
        |> Enum.map(&Worker.new(%{"turn_id" => &1}))
        |> Enum.chunk_every(@enqueue_chunk)
        |> Enum.each(&Oban.insert_all/1)
      end

      cluster =
        if params["cluster"] and not params["dry_run"],
          do: cluster(generation),
          else: nil

      {:ok,
       %{
         "generation" => "#{generation.model_id}@#{generation.model_revision}",
         "eligible" => length(all_ids),
         "enqueued" => if(params["dry_run"], do: 0, else: length(ids)),
         "cluster" => cluster
       }}
    else
      {:error, %{"code" => "intel_off", "message" => "local intelligence is off"}}
    end
  end

  defp cluster(generation) do
    case Clustering.run(generation) do
      {:ok, facts} -> stringify_map(facts)
      {:error, {:corpus_too_small, count}} -> %{"status" => "insufficient", "count" => count}
      {:error, :unconfigured} -> %{"status" => "unconfigured"}
    end
  end

  defp reingest_ids(params) do
    query =
      from r in "gateway_requests",
        order_by: [asc: r.requested_at],
        select: type(r.id, Ecto.UUID)

    query =
      case params["scope"] do
        "request" -> where(query, [r], r.id == ^Ecto.UUID.dump!(params["value"]))
        "session" -> where(query, [r], r.session_id == ^params["value"])
        "since" -> where(query, [r], r.requested_at >= ^parse_datetime(params["value"]))
        "stale" -> where(query, [r], r.derive_version < ^Derive.derive_version())
        "undelivered" -> where(query, [r], is_nil(r.derived_at))
      end

    query = if params["limit"], do: limit(query, ^params["limit"]), else: query
    Repo.all(query)
  end

  defp claim(operation_id) do
    now = DateTime.utc_now(:second)

    {count, _rows} =
      Repo.update_all(
        from(o in Operation, where: o.id == ^operation_id and o.status == "queued"),
        set: [status: "running", started_at: now, updated_at: now]
      )

    cond do
      count == 1 ->
        operation = Repo.get!(Operation, operation_id)
        broadcast(operation)
        {:ok, operation}

      Repo.get(Operation, operation_id) == nil ->
        {:error, :not_found}

      true ->
        {:error, :cancelled}
    end
  end

  defp settle(operation, {:ok, result}),
    do: update_outcome(operation, "succeeded", result, nil)

  defp settle(operation, {:error, error}) do
    update_outcome(operation, "failed", nil, error["code"] || "operation_failed")
  end

  defp update_outcome(operation, status, result, error_code) do
    now = DateTime.utc_now(:second)

    {_, updated} =
      Repo.update_all(
        from(o in Operation, where: o.id == ^operation.id and o.status == "running", select: o),
        set: [
          status: status,
          result: result,
          error_code: error_code,
          finished_at: now,
          updated_at: now
        ]
      )

    Enum.each(updated, &broadcast/1)
  end

  defp broadcast(operation) do
    Ixway.Commands.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ixway.PubSub, @topic, {__MODULE__, operation.id})
    end)

    operation
  end

  defp bounded_items(items, key) do
    %{"count" => length(items), key => Enum.take(items, @max_result_items)}
  end

  defp stringify_map(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp exception_code(exception) do
    exception.__struct__
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  defp optional_positive(params, key) do
    case blank_to_nil(value(params, key)) do
      nil -> {:ok, nil}
      integer when is_integer(integer) and integer > 0 -> {:ok, integer}
      string when is_binary(string) -> parse_positive(string)
      _invalid -> {:error, :invalid_params}
    end
  end

  defp parse_positive(value) do
    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> {:ok, integer}
      _invalid -> {:error, :invalid_params}
    end
  end

  defp boolean(params, key) do
    case value(params, key) do
      true -> {:ok, true}
      false -> {:ok, false}
      value when value in ["true", "on", "1"] -> {:ok, true}
      value when value in [nil, "", "false", "0"] -> {:ok, false}
      _invalid -> {:error, :invalid_params}
    end
  end

  defp validate_scope_value(scope, value) when scope in ~w(undelivered stale) do
    if blank_to_nil(value) == nil, do: :ok, else: {:error, :invalid_params}
  end

  defp validate_scope_value("request", value) do
    case Ecto.UUID.cast(value) do
      {:ok, _id} -> :ok
      :error -> {:error, :invalid_params}
    end
  end

  defp validate_scope_value("since", value) do
    case optional_datetime(value) do
      {:ok, %DateTime{}} -> :ok
      _invalid -> {:error, :invalid_params}
    end
  end

  defp validate_scope_value("session", value) do
    if is_binary(value) and value != "", do: :ok, else: {:error, :invalid_params}
  end

  defp optional_datetime(value) when value in [nil, ""], do: {:ok, nil}

  defp optional_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      {:error, _reason} ->
        case Date.from_iso8601(value) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[00:00:00], "Etc/UTC")}
          {:error, _reason} -> {:error, :invalid_params}
        end
    end
  end

  defp parse_datetime(nil), do: nil
  defp parse_datetime(value), do: value |> optional_datetime() |> elem(1)

  defp value(params, "scope"), do: Map.get(params, "scope", Map.get(params, :scope))
  defp value(params, "value"), do: Map.get(params, "value", Map.get(params, :value))
  defp value(params, "limit"), do: Map.get(params, "limit", Map.get(params, :limit))
  defp value(params, "sessions"), do: Map.get(params, "sessions", Map.get(params, :sessions))
  defp value(params, "dry_run"), do: Map.get(params, "dry_run", Map.get(params, :dry_run))
  defp value(params, "cluster"), do: Map.get(params, "cluster", Map.get(params, :cluster))
  defp value(params, "since"), do: Map.get(params, "since", Map.get(params, :since))
  defp value(params, "chain_id"), do: Map.get(params, "chain_id", Map.get(params, :chain_id))
  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value
end
