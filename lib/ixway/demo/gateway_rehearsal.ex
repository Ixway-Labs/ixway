defmodule Ixway.Demo.GatewayRehearsal do
  @moduledoc """
  Six actual gateway requests against a finite loopback mock in a fresh owned lane.

  This lane never reuses the company's replay ledger or its immutable receipt.
  Bodies, models, usage and upstream failures are authored fixtures. Dispatch,
  fallback, streaming, keepalive and settlement are observed through real local
  sockets. Stored environment/workflow provenance remains client assertions;
  the dedicated database, exact system-key id and receipt correlate the run,
  without claiming runtime attestation or real-provider behavior.

  This first wire qualification requires a fresh traffic ledger. Re-execution
  after any recorded request refuses rather than pretending a network request
  has the direct replay lane's deterministic insertion semantics.
  """
  import Ecto.Query
  alias Ixway.Demo.{Catalog, Safety}
  alias Ixway.Demo.GatewayRehearsalBoundary, as: Boundary
  alias Ixway.Demo.GatewayRehearsalServer, as: Server
  alias Ixway.Demo.GatewayRehearsalStub, as: Stub
  alias Ixway.Execution.Project
  alias Ixway.Gateway.Keys
  alias Ixway.Observe
  alias Ixway.Observe.{CaptureBody, DeriveBatch, RawCapture, RequestRecord}
  alias Ixway.Repo

  @pending ~w(available scheduled retryable executing)

  @doc "Runs a fixed six-case plan; only the client request budget is configurable (5–15 seconds)."
  @spec run(context :: map(), opts :: keyword()) :: {:ok, map()} | {:error, term()}
  def run(context, opts \\ []) do
    with {:ok, timeout} <- timeout(opts),
         :ok <- Safety.validate_context(context),
         true <- Boundary.profile?(context.specification),
         :ok <- Boundary.fresh?(),
         :ok <- prepare_translation() do
      start(context, timeout)
    else
      false -> {:error, :unauthorized_gateway_rehearsal}
      error -> error
    end
  end

  # ReqLLM lazily loads the packaged model catalogue for translation. Do
  # that before opening the listeners so a cold VM gets the same bounded
  # client request budget as one that already served a translated request.
  defp prepare_translation do
    case LLMDB.Catalog.ensure_loaded() do
      :ok -> :ok
      {:error, _} -> {:error, :catalogue_unavailable}
    end
  end

  defp timeout(opts) do
    with {:ok, values} <- Keyword.validate(opts, timeout: 15_000),
         timeout when is_integer(timeout) and timeout in 5_000..15_000 <- values[:timeout] do
      {:ok, timeout}
    else
      _ -> {:error, :invalid_rehearsal_options}
    end
  end

  defp start(context, timeout) do
    {:ok, state} = Agent.start_link(fn -> %{hits: [], ingress: []} end)

    try do
      start_stub(context, state, timeout)
    after
      stop(state)
    end
  end

  defp start_stub(context, state, timeout) do
    {:ok, stub, stub_url} = Stub.start_link(state)

    try do
      start_server(context, state, stub, stub_url, timeout)
    after
      stop(stub)
      Observe.sync(3_000)
    end
  end

  defp start_server(context, state, stub, stub_url, timeout) do
    {:ok, server, gateway_url} = Server.start_link(state)

    allowance = %{
      gateway: Boundary.runtime(stub_url),
      key_name: Boundary.key_name(),
      key_expires_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(300),
      stub_url: stub_url,
      gateway_url: gateway_url
    }

    try do
      Safety.with_gateway_rehearsal(context, allowance, fn ->
        try do
          execute(context, allowance, state, timeout)
        after
          stop(server)
          stop(stub)
          Observe.sync(3_000)
        end
      end)
    after
      stop(server)
    end
  end

  defp stop(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 2_000)
  catch
    :exit, _ -> :ok
  end

  defp execute(context, allowance, state, timeout) do
    started = System.monotonic_time(:millisecond)

    with {:ok, key, token} <- issue_key(allowance),
         :ok <- Safety.validate_context(context, phase: :gateway_rehearsal),
         {:ok, responses} <- requests(context, allowance.gateway_url, token, started + timeout),
         :ok <- Observe.sync(3_000),
         {:ok, jobs} <- derive(),
         {:ok, observed} <- qualify(key.id, responses, Agent.get(state, & &1.hits)) do
      {:ok,
       %{
         dataset_id: context.dataset_id,
         lane: Boundary.lane(),
         catalog_version: Catalog.version(),
         catalog_sha256: Catalog.fingerprint(),
         evidence_origin: "synthetic_loopback_gateway_rehearsal",
         provenance_trust:
           "client assertions correlated with owned key and receipt; not runtime attestation",
         key_id: key.id,
         requests: length(observed),
         cases: observed,
         derived_jobs: jobs,
         actual_stub_calls: length(Agent.get(state, & &1.hits)),
         external_provider_calls: 0,
         costs:
           "Measured mock tokens priced by the local token pricing policy. Incomplete usage is unpriced.",
         duration_ms: System.monotonic_time(:millisecond) - started,
         listeners: Map.take(allowance, [:gateway_url, :stub_url]),
         limits: %{
           client_request_budget_ms: timeout,
           per_request_receive_timeout_ms: 2_000,
           pipeline_flush_timeout_ms: 3_000,
           derive_jobs: 6,
           gateway_requests: 6,
           stub_calls: 12,
           database_query_timeout_ms: Repo.config()[:timeout] || 15_000,
           key_expires_at: allowance.key_expires_at
         }
       }}
    else
      {:error, reason} -> {:error, {:gateway_rehearsal_failed, reason}}
      _ -> {:error, {:gateway_rehearsal_failed, :unexpected_result}}
    end
  end

  defp issue_key(allowance) do
    Keys.create_key_system(%{
      name: allowance.key_name,
      project_id: Project.default_id(),
      status: "active",
      raw_capture: true,
      expires_at: allowance.key_expires_at,
      rpm_limit: 60,
      tpm_limit: 100_000
    })
  end

  defp requests(context, url, token, deadline) do
    Enum.reduce_while(Boundary.cases(), {:ok, []}, fn case_id, {:ok, acc} ->
      case request(context, url, token, case_id, deadline) do
        {:ok, response} -> {:cont, {:ok, acc ++ [response]}}
        error -> {:halt, error}
      end
    end)
  end

  defp request(context, url, token, case_id, deadline) do
    remaining = min(deadline - System.monotonic_time(:millisecond), 2_000)

    if remaining <= 0 do
      {:error, :rehearsal_deadline}
    else
      path = if case_id == "translated", do: "/v1/chat/completions", else: "/v1/messages"

      case Req.post(url <> path,
             json: body(case_id),
             headers: headers(context, token, case_id),
             retry: false,
             redirect: false,
             decode_body: false,
             receive_timeout: remaining,
             finch: [pool_timeout: 1_000]
           ) do
        {:ok, response} -> response(case_id, response)
        {:error, _reason} -> {:error, {:client_transport, case_id}}
      end
    end
  end

  defp headers(context, token, case_id) do
    a = Boundary.assertions()
    employee = Enum.find(Catalog.employees(), &(&1.id == Boundary.job().employee_id))

    [
      {"x-ixway-key", token},
      {"x-ixway-session-id", context.dataset_id <> ":" <> case_id},
      {"x-ixway-user", employee.asserted_user},
      {"x-ixway-application", a.application_name},
      {"x-ixway-environment", a.environment},
      {"x-ixway-release", a.release},
      {"x-ixway-workflow", Boundary.workflow(case_id)},
      {"x-ixway-workflow-version", a.workflow_version},
      {"x-ixway-conversation-id", context.dataset_id <> ":" <> case_id}
    ]
  end

  defp body(case_id) do
    job = Boundary.job()
    model = if case_id == "failover", do: Boundary.alias_name(), else: Boundary.model()

    %{
      model: model,
      max_tokens: 64,
      stream: case_id not in ["buffered", "failover"],
      messages: [
        %{
          role: "user",
          content:
            "Synthetic gateway rehearsal #{case_id}. Fictional catalog job #{job.id}: #{job.title}. No external work or provider call occurs."
        }
      ]
    }
  end

  defp response(case_id, response) do
    id = response.headers |> Map.get("x-ixway-request-id", []) |> List.first()

    with {:ok, _} <- Ecto.UUID.cast(id),
         true <- response.status == 200,
         true <- wire_ok?(case_id, response.body) do
      {:ok,
       %{
         case_id: case_id,
         request_id: id,
         http_status: response.status,
         keepalive_comments: length(Regex.scan(~r/^: keepalive/m, response.body)),
         terminal_seen: terminal?(case_id, response.body)
       }}
    else
      _ -> {:error, {:unexpected_wire_response, case_id, response.status}}
    end
  end

  defp wire_ok?("interrupted", body),
    do:
      String.contains?(body, "event: error") and not String.contains?(body, "event: message_stop")

  defp wire_ok?("keepalive", body),
    do: String.contains?(body, ": keepalive") and terminal?("keepalive", body)

  defp wire_ok?("translated", body),
    do:
      String.contains?(body, "Fictional gateway rehearsal complete.") and
        terminal?("translated", body)

  defp wire_ok?(case_id, body) when case_id in ["buffered", "failover"],
    do: String.contains?(body, "Fictional gateway rehearsal complete.")

  defp wire_ok?(case_id, body), do: terminal?(case_id, body)
  defp terminal?("translated", body), do: String.contains?(body, "[DONE]")
  defp terminal?(_, body), do: String.contains?(body, "event: message_stop")

  defp derive do
    jobs = Repo.all(from j in Oban.Job, where: j.queue == "derive" and j.state in ^@pending)
    ids = Repo.all(from r in RequestRecord, select: r.id)

    cond do
      Enum.any?(
        jobs,
        fn job ->
          members = DeriveBatch.members(job)
          job.state == "executing" or members == [] or Enum.any?(members, &(&1 not in ids))
        end
      ) ->
        {:error, :foreign_or_executing_derive_jobs}

      jobs == [] ->
        {:ok, 0}

      true ->
        result =
          Oban.drain_queue(
            queue: :derive,
            with_limit: length(jobs),
            with_scheduled: true,
            with_safety: false
          )

        if result.success == length(jobs),
          do: {:ok, result.success},
          else: {:error, {:derive_incomplete, result}}
    end
  end

  defp qualify(key_id, responses, hits) do
    rows = Repo.all(from r in RequestRecord, where: r.virtual_key_id == ^key_id)

    if length(rows) == 6 and Enum.all?(responses, &stored_ok?(&1, rows, hits)) do
      {:ok,
       Enum.map(responses, fn response ->
         row = Enum.find(rows, &(&1.id == response.request_id))

         Map.merge(response, %{
           job_id: Boundary.job().id,
           workflow: row.workflow_name,
           dispatched_backend: row.backend_id,
           resolved_model: row.resolved_model,
           status: row.status,
           interrupted: row.interrupted,
           unpriced: row.unpriced,
           derived_session_id: row.derived_session_id,
           upstream_attempts: get_in(row.routing_decision, ["attempts"]),
           stub_hits: Enum.filter(hits, &(&1.case_id == response.case_id))
         })
       end)}
    else
      {:error, :wire_storage_mismatch}
    end
  end

  defp stored_ok?(response, rows, hits) do
    case Enum.find(rows, &(&1.id == response.request_id)) do
      nil ->
        false

      row ->
        base_stored?(row) and outcome_stored?(response, row) and
          hits_match?(response.case_id, row, hits) and captured?(row)
    end
  end

  defp base_stored?(row),
    do:
      not is_nil(row.derived_session_id) and
        (Boundary.local_policy?(row) or
           (row.interrupted and row.unpriced and is_nil(row.cost_usd)))

  defp outcome_stored?(%{case_id: "interrupted"}, row), do: row.status != "ok" and row.interrupted
  defp outcome_stored?(_response, row), do: row.status == "ok" and not row.interrupted

  defp hits_match?("failover", row, hits) do
    selected = Enum.filter(hits, &(&1.case_id == "failover"))

    Enum.map(selected, & &1.backend) == ["primary", "fallback"] and
      row.backend_id == "demo-gateway-fallback"
  end

  defp hits_match?(case_id, row, hits) do
    Enum.count(hits, &(&1.case_id == case_id and &1.backend == "primary")) == 1 and
      row.backend_id == "demo-gateway-primary"
  end

  defp captured?(row) do
    case Repo.get_by(RawCapture, gateway_request_id: row.id) do
      nil ->
        false

      capture ->
        is_binary(CaptureBody.request_body(capture)) and
          not String.contains?(CaptureBody.response_body(capture) || "", ": keepalive")
    end
  end
end
