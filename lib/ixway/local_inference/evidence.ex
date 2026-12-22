defmodule Ixway.LocalInference.Evidence do
  @moduledoc """
  Joins completed, session-disjoint helper trials, independent artifacts and
  actual gateway settlements into a narrowly applicable production proposal.
  Model class declarations, calibration imports and rescued outcomes cannot
  create this evidence. UNPRICED rows support quality/latency claims only.
  """
  import Ecto.Query
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Gateway.Qualification.{Contract, Identity}
  alias Ixway.LocalInference.{Control, Helper, Resource, Run, Runner, Step}
  alias Ixway.Observe.RequestRecord
  alias Ixway.Repo

  @doc "Builds a grant payload from an owner’s paired helper trials and selected entrypoint."
  @spec build(term(), [String.t()], String.t()) :: {:ok, map()} | {:error, atom()}
  def build(scope, ids, entrypoint) do
    with :ok <- Control.owner(scope),
         {:ok, data} <- collect(ids),
         true <- is_binary(entrypoint) and byte_size(entrypoint) in 1..255 do
      {:ok, payload(data, entrypoint)}
    else
      false -> {:error, :invalid_entrypoint}
      error -> error
    end
  end

  @doc "Reconstructs the grant from its trial evidence and rejects any change."
  @spec validate(map()) :: :ok | {:error, atom()}
  def validate(%{"version" => 2, "evidence_ids" => ids} = grant) do
    with {:ok, data} <- collect(ids),
         expected <- payload(data, grant["entrypoint"]),
         true <- expected == grant do
      :ok
    else
      false -> {:error, :task_evidence_changed}
      error -> error
    end
  end

  def validate(_), do: {:error, :task_evidence_required}

  @doc "Resolves the common project from a validated pair of trials."
  @spec project(map()) :: {:ok, term()} | {:error, atom()}
  def project(payload) do
    with {:ok, data} <- collect(payload["evidence_ids"]), do: {:ok, hd(data.runs).project_id}
  end

  @doc "Off-path projection, grouped so shared evidence is rechecked once per refresh."
  @spec eligible([map()]) :: [map()]
  def eligible(grants) do
    grants
    |> Enum.group_by(& &1.payload["evidence_ids"])
    |> Enum.flat_map(fn {_ids, rows} ->
      case validate(hd(rows).payload) do
        :ok -> Enum.filter(rows, &validate_shape?(&1.payload, hd(rows).payload))
        _ -> []
      end
    end)
  end

  defp validate_shape?(grant, reference),
    do: Map.delete(grant, "entrypoint") == Map.delete(reference, "entrypoint")

  @doc "Loads and checks the development and confirmation runs together with their supporting evidence."
  @spec collect([String.t()]) :: tuple()
  def collect(ids) when is_list(ids) and length(ids) == 2 do
    with true <- Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) and Enum.uniq(ids) == ids,
         runs when length(runs) == 2 <- Repo.all(from r in Run, where: r.id in ^ids),
         true <- Enum.sort(Enum.map(runs, & &1.payload["split"])) == ~w(confirmation development),
         true <- Enum.all?(runs, &valid_run?/1),
         true <- coherent?(runs),
         true <-
           Identity.treatment(
             :openai_chat,
             Base.decode16!(hd(runs).payload["gateway_code"], case: :lower)
           ) == hd(runs).payload["treatment_fingerprint"],
         steps <-
           Repo.all(from s in Step, where: s.run_id in ^ids, order_by: [asc: s.inserted_at]),
         true <- length(steps) == 8 and Enum.all?(steps, &valid_step?(&1, runs)),
         {:ok, treatments} <- treatments(steps),
         {:ok, backend} <- Registry.backend(hd(runs).payload["backend"]),
         %Resource{state: "leased"} = resource <- Repo.get(Resource, hd(runs).resource_key),
         true <-
           resource.generation == hd(runs).resource_generation and
             Identity.deployment(backend, hd(runs).payload["model"]) ==
               hd(runs).payload["deployment_fingerprint"] do
      {:ok,
       %{runs: runs, steps: steps, treatments: treatments, backend: backend, resource: resource}}
    else
      _ -> {:error, :task_evidence_unavailable}
    end
  rescue
    _ in [ArgumentError, KeyError, File.Error] -> {:error, :task_evidence_unavailable}
  end

  def collect(_), do: {:error, :task_evidence_required}

  defp valid_run?(run) do
    expected = Helper.cases(run.payload["split"])
    cases = run.outcomes["cases"] || %{}

    run.state == "completed" and run.payload["workflow_revision"] == Helper.revision() and
      run.payload["harness_revision"] == Runner.revision() and
      is_struct(run.completed_at, DateTime) and
      DateTime.diff(DateTime.utc_now(), run.completed_at, :second) in 0..86_400 and
      Enum.sort(Map.keys(cases)) == Enum.sort(expected) and
      Enum.all?(cases, fn {id, result} -> artifact_valid?(run, id, result) end)
  end

  # The database UUID and the exact frozen Helper case set are checked before
  # this walk. Only the literal report filename is read; never a model path.
  # sobelow_skip ["Traversal.FileModule"]
  defp artifact_valid?(run, id, result) do
    root = Path.join(System.tmp_dir!(), "ixway-local-trial-" <> run.id)
    path = Path.join([root, id, "report.json"])

    with "passed" <- result["state"],
         true <- is_integer(result["latency_ms"]) and result["latency_ms"] in 0..120_000,
         true <- root == run.outcomes["artifact_root"],
         {:ok, %{type: :regular, size: size}} when size <= 65_536 <- File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == result["artifact_sha256"] and
        Helper.check(id, bytes, true)
    else
      _ -> false
    end
  end

  defp coherent?(runs) do
    fields =
      ~w(backend model deployment_fingerprint treatment_fingerprint workflow_revision harness_revision assurance_basis assurance_ref protocol_headers_fingerprint gateway_code)

    Enum.uniq(Enum.map(runs, &Map.take(&1.payload, fields))) |> length() == 1 and
      length(Enum.uniq(Enum.map(runs, &{&1.project_id, &1.resource_key, &1.resource_generation}))) ==
        1 and
      sessions_disjoint?(runs)
  end

  defp sessions_disjoint?(runs) do
    sessions =
      Enum.flat_map(runs, fn run ->
        Enum.map(run.outcomes["cases"], fn {_, result} -> result["session"] end)
      end)

    Enum.all?(sessions, &is_binary/1) and length(sessions) == length(Enum.uniq(sessions))
  end

  defp valid_step?(step, runs) do
    run = Enum.find(runs, &(&1.id == step.run_id))

    request_ids =
      Enum.flat_map(run.outcomes["cases"], fn {_, result} -> result["request_ids"] end)

    case Repo.get(RequestRecord, step.gateway_request_id) do
      %RequestRecord{} = row ->
        features = request_features(row)
        physical = Map.get(features, "physical_resource", %{})
        treatment = Map.get(features, "qualification_treatment", %{})

        step.state == "recorded" and step.gateway_request_id in request_ids and
          step_identity?(row, run) and step_custody?(physical, run) and
          step_treatment?(treatment, step) and
          accounted_run?(features, row, run)

      _ ->
        false
    end
  end

  defp accounted_run?(features, row, run),
    do:
      get_in(features, ["qualification", "grant_id"]) == run.id and known_usage?(row.usage || %{})

  defp request_features(row), do: get_in(row.routing_decision || %{}, ["feature_values"]) || %{}

  defp step_treatment?(treatment, step),
    do:
      treatment == step.facts["treatment"] and treatment["request_digest"] == step.request_digest

  defp step_identity?(row, run),
    do:
      row.virtual_key_id == run.key_id and row.backend_id == run.payload["backend"] and
        row.resolved_model == run.payload["model"] and row.request_class == "ixway_qualification" and
        row.http_status == 200 and not row.interrupted

  defp step_custody?(physical, run),
    do:
      physical["engine_release"] == "completed" and physical["custody"] == "accepted" and
        physical["resource_generation"] == run.resource_generation

  defp known_usage?(usage) do
    usage["usage_complete"] != false and
      Enum.all?(~w(input_tokens output_tokens), &(is_integer(usage[&1]) and usage[&1] >= 0)) and
      usage["output_tokens"] <= 256 and usage["input_tokens"] + usage["output_tokens"] <= 4096
  end

  defp treatments(steps) do
    grouped =
      Enum.group_by(steps, & &1.request_digest, & &1.facts["treatment"]["forwarded_digest"])

    if Enum.all?(grouped, fn {_, values} ->
         length(Enum.uniq(values)) == 1 and is_binary(hd(values))
       end),
       do: {:ok, Map.new(grouped, fn {hash, values} -> {hash, hd(values)} end)},
       else: {:error, :gateway_treatment_inconsistent}
  end

  defp payload(data, entrypoint) do
    run = hd(data.runs)
    envelope = data.resource.payload
    ids = Enum.sort(Enum.map(data.runs, & &1.id))

    %{
      "version" => 2,
      "entrypoint" => entrypoint,
      "cohort" => "bounded-helper:" <> Helper.revision(),
      "matcher" => "closed_tool_history_sha256_v1",
      "request_digests" => Enum.sort(Map.keys(data.treatments)),
      "request_treatments" => data.treatments,
      "deployment_fingerprint" => run.payload["deployment_fingerprint"],
      "treatment_fingerprint" => run.payload["treatment_fingerprint"],
      "protocol_headers_fingerprint" => run.payload["protocol_headers_fingerprint"],
      "dialects" => ["openai_chat"],
      "residency" => "local_only",
      "max_request_bytes" => envelope["max_request_bytes"],
      "max_output_tokens" => 256,
      "context_tokens" => envelope["context_tokens"],
      "template_reserve_tokens" => envelope["template_reserve_tokens"],
      "resource_key" => Backend.capacity_key(data.backend),
      "backend" => data.backend.id,
      "model" => run.payload["model"],
      "assurance_basis" => "immutable_deployment",
      "assurance_ref" => run.payload["assurance_ref"],
      "evidence_ref" => "runs:" <> Contract.digest(ids),
      "evidence_ids" => ids,
      "subject" => "local_model"
    }
  end
end
