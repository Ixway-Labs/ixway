defmodule Ixway.LocalInference.Runner do
  @moduledoc """
  Explicit, local-only serving-path client for the frozen repository helper.
  No redirects, network retries, shell tools or arbitrary file access. Each
  case gets two generations and at most 120 seconds within the original run
  deadline. Unknown usage, settlement or engine release stops the run.
  """
  alias Ixway.Gateway.InternalAuth
  alias Ixway.Gateway.Qualification.{Authority, Contract}
  alias Ixway.LocalInference.{Helper, Run, Runs}
  alias Ixway.Observe
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Fingerprints the local trial client included in the qualification evidence."
  @spec revision() :: String.t()
  def revision, do: Contract.digest({1, __MODULE__.module_info(:md5)})

  @spec run(String.t(), String.t()) :: tuple()
  # Paths use the loaded database UUID, frozen Helper case IDs and literal filenames only.
  # No model output or submitted path enters these filesystem operations.
  # sobelow_skip ["Traversal.FileModule"]
  @doc "Executes a trial through the local serving path outside the caller’s database transaction."
  def run(id, gateway_url) do
    with false <- Repo.in_transaction?(),
         :ok <- loopback(gateway_url),
         %Run{state: "running"} = run <- Repo.get(Run, id),
         :ok <- Runs.authorized(run),
         :ok <- Runs.current(run) do
      root = Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)

      case File.mkdir(root) do
        :ok -> run_owned(run, gateway_url, root)
        {:error, :eexist} -> {:error, :trial_already_started}
        {:error, _} -> Runs.finish(id, "incomplete", %{"reason" => "runner_failed"})
      end
    else
      _ -> {:error, :trial_not_admitted}
    end
  end

  # The admitted runner exclusively created this UUID-based directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp run_owned(%{id: id} = run, gateway_url, root) do
    File.chmod!(root, 0o700)
    result = execute_cases(run, gateway_url, root)

    case result do
      {:ok, outcomes} ->
        Runs.finish(id, "completed", %{"cases" => outcomes, "artifact_root" => root})

      {:error, reason, outcomes} ->
        Runs.finish(id, "incomplete", %{
          "cases" => outcomes,
          "artifact_root" => root,
          "reason" => Atom.to_string(reason)
        })
    end
  rescue
    _error ->
      Runs.finish(id, "incomplete", %{"reason" => "runner_failed"})
  catch
    :exit, _ -> Runs.finish(id, "incomplete", %{"reason" => "runner_exit"})
  end

  # Paths use the loaded database UUID, frozen Helper case IDs and literal filenames only.
  # No model output or submitted path enters these filesystem operations.
  # sobelow_skip ["Traversal.FileModule"]
  defp execute_cases(run, url, root) do
    case_ids = Helper.cases(run.payload["split"])

    offered =
      Map.new(case_ids, &{&1, %{"state" => "not_started", "reason" => "stopped_before_dispatch"}})

    Enum.reduce_while(case_ids, {:ok, offered}, fn id, {:ok, outcomes} ->
      started = System.monotonic_time(:millisecond)
      path = Path.join(root, id)
      File.mkdir!(path)
      File.mkdir!(Path.join(path, "config"))
      File.write!(Path.join(path, "config/settings.txt"), Helper.contents(id))

      case execute_case(run, url, path, id) do
        {:ok, result} ->
          elapsed = System.monotonic_time(:millisecond) - started
          result = Map.put(result, "latency_ms", elapsed)

          result = deadline_result(result, elapsed)

          {:cont, {:ok, Map.put(outcomes, id, result)}}

        {:error, reason} ->
          {:halt,
           {:error, reason,
            Map.put(outcomes, id, %{"state" => "unknown", "reason" => Atom.to_string(reason)})}}
      end
    end)
  end

  defp execute_case(run, url, root, id) do
    deadline = System.monotonic_time(:millisecond) + run.payload["per_task_seconds"] * 1000
    session = "local-trial:" <> run.id <> ":" <> id
    body = Helper.body(id, run.payload["model"])

    with {:ok, response, first_id} <- send_turn(run, id, body, url, session, deadline) do
      case response["choices"] do
        [%{"message" => %{"tool_calls" => [call]} = assistant}] ->
          execute_tool(run, {url, root, id, session, deadline}, body, assistant, call, first_id)

        _ ->
          finish_case(root, id, response, false, [first_id], session)
      end
    end
  end

  defp deadline_result(%{"state" => "passed"} = result, elapsed) when elapsed > 120_000,
    do: Map.merge(result, %{"state" => "failed", "reason" => "task_deadline"})

  defp deadline_result(result, _elapsed), do: result

  # Paths use the loaded database UUID, frozen Helper case IDs and literal filenames only.
  # No model output or submitted path enters these filesystem operations.
  # sobelow_skip ["Traversal.FileModule"]
  defp execute_tool(run, {url, root, id, session, deadline}, body, assistant, call, first_id) do
    with {:ok, "config/settings.txt"} <- Helper.tool_path(call),
         {:ok, contents} <- File.read(Path.join(root, "config/settings.txt")) do
      messages =
        body["messages"] ++
          [assistant, %{"role" => "tool", "tool_call_id" => call["id"], "content" => contents}]

      with {:ok, final, second_id} <-
             send_turn(run, id, %{body | "messages" => messages}, url, session, deadline),
           do: finish_case(root, id, final, true, [first_id, second_id], session)
    else
      _ ->
        {:ok,
         %{
           "state" => "failed",
           "reason" => "tool_not_granted",
           "request_ids" => [first_id],
           "session" => session
         }}
    end
  end

  # Paths use the loaded database UUID, frozen Helper case IDs and literal filenames only.
  # No model output or submitted path enters these filesystem operations.
  # sobelow_skip ["Traversal.FileModule"]
  defp finish_case(root, id, response, used_tool, ids, session) do
    output =
      case response["choices"] do
        [%{"message" => %{"content" => content}}] when is_binary(content) -> content
        _ -> ""
      end

    File.write!(Path.join(root, "report.json"), output)
    hash = :crypto.hash(:sha256, output) |> Base.encode16(case: :lower)
    passed = Helper.check(id, output, used_tool)

    {:ok,
     %{
       "state" => if(passed, do: "passed", else: "failed"),
       "checker" => Helper.revision(),
       "artifact_sha256" => hash,
       "request_ids" => ids,
       "session" => session
     }}
  end

  defp send_turn(run, case_id, body, url, session, deadline) do
    with {:ok, step} <- Runs.authorize_step(run.id, case_id, body) do
      response =
        with {:ok, %{trial: %{run_id: id}, deadline: run_deadline}} when id == run.id <-
               Authority.lookup(run.key_id),
             timeout when timeout > 0 <-
               min(deadline, run_deadline) - System.monotonic_time(:millisecond),
             do: request(url, body, step.id, session, timeout),
             else: (_ -> {:error, :trial_not_admitted})

      record_response(run, step, response)
    end
  end

  defp record_response(run, step, {:ok, response}) do
    request_id = response_id(response)
    Observe.sync()

    result =
      with 200 <- response.status,
           false <- Map.get(response.private, :trial_overflow, false),
           true <- is_binary(request_id),
           {:ok, decoded} <- Jason.decode(IO.iodata_to_binary(response.body || [])),
           {:ok, facts} <- settled(run, request_id),
           do: {:ok, decoded, facts}

    case result do
      {:ok, decoded, facts} ->
        {:ok, _} = Runs.complete_step(step.id, request_id, facts)
        {:ok, decoded, request_id}

      _ ->
        Runs.complete_step(step.id, request_id, %{
          "state" => "unknown",
          "reason" => "usage_or_work_unresolved",
          "http_status" => response.status
        })

        {:error, :usage_or_work_unresolved}
    end
  end

  defp record_response(_run, step, _) do
    Runs.complete_step(step.id, nil, %{
      "state" => "unknown",
      "reason" => "transport_or_authority_unresolved"
    })

    {:error, :usage_or_work_unresolved}
  end

  defp response_id(response) do
    with [id] <- Map.get(response.headers, "x-ixway-request-id", []),
         {:ok, id} <- Ecto.UUID.cast(id),
         do: id,
         else: (_ -> nil)
  end

  defp settled(run, request_id) do
    case Repo.get(RequestRecord, request_id) do
      %RequestRecord{} = row ->
        {physical, treatment, usage} = settlement_facts(row)

        if settled_identity?(run, row) and known_usage?(usage) and
             released?(physical) and treatment_known?(treatment) do
          {:ok,
           %{
             "state" => "recorded",
             "usage" => usage,
             "physical" => physical,
             "treatment" => treatment,
             "unpriced" => row.unpriced,
             "cost_usd" => if(row.cost_usd, do: Decimal.to_string(row.cost_usd), else: nil)
           }}
        else
          {:error, :settlement_unqualified}
        end

      nil ->
        {:error, :settlement_missing}
    end
  end

  defp settlement_facts(row) do
    features = get_in(row.routing_decision || %{}, ["feature_values"]) || %{}

    {Map.get(features, "physical_resource", %{}),
     Map.get(features, "qualification_treatment", %{}), row.usage || %{}}
  end

  defp settled_identity?(run, row),
    do:
      row.virtual_key_id == run.key_id and row.backend_id == run.payload["backend"] and
        row.resolved_model == run.payload["model"] and not row.interrupted and
        row.http_status == 200

  defp known_usage?(usage) do
    usage["usage_complete"] != false and
      Enum.all?(~w(input_tokens output_tokens), &(is_integer(usage[&1]) and usage[&1] >= 0)) and
      usage["output_tokens"] <= 256 and usage["input_tokens"] + usage["output_tokens"] <= 4096
  end

  defp released?(physical),
    do: physical["engine_release"] == "completed" and physical["custody"] == "accepted"

  defp treatment_known?(treatment),
    do: is_binary(treatment["request_digest"]) and is_binary(treatment["forwarded_digest"])

  defp request(url, body, nonce, session, timeout) do
    Req.post(String.trim_trailing(url, "/") <> "/v1/chat/completions",
      json: body,
      headers:
        InternalAuth.headers("qualification") ++
          [
            {"content-type", "application/json"},
            {"accept", "application/json"},
            {"x-ixway-trial-attempt", nonce},
            {"x-ixway-session-id", session}
          ],
      retry: false,
      redirect: false,
      decode_body: false,
      receive_timeout: timeout,
      request_timeout: timeout,
      into: &collect/2
    )
  end

  defp collect({:data, bytes}, {request, response}) do
    size = Map.get(response.private, :trial_bytes, 0) + byte_size(bytes)

    if size > 262_144 do
      {:halt, {request, Req.Response.put_private(response, :trial_overflow, true)}}
    else
      {:cont,
       {request,
        response
        |> Req.Response.put_private(:trial_bytes, size)
        |> Map.put(:body, [response.body || [], bytes])}}
    end
  end

  defp loopback(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %{scheme: "http", host: host, path: path, userinfo: nil, query: nil, fragment: nil}}
      when host in ["127.0.0.1", "::1"] and path in [nil, "", "/"] ->
        :ok

      _ ->
        {:error, :same_node_loopback_required}
    end
  end

  defp loopback(_), do: {:error, :same_node_loopback_required}
end
