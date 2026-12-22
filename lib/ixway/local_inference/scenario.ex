defmodule Ixway.LocalInference.Scenario do
  @moduledoc """
  Read-only capacity sensitivity for a current finite grant and calibration v2.
  Arrival metadata contains no prompts. Forecasts use dispatch-time input/output
  bounds, preserve session dependencies and retain every offered request. Extra
  devices, idle starts and outages are explicit assumptions, never admission or
  measurements. This does not predict answer quality or actual GPU utilization.
  """
  alias Ixway.Fleet.{Calibration, CalibrationV2}
  alias Ixway.Gateway.{Backend, Registry}
  alias Ixway.Gateway.Qualification.{Authority, Contract}
  alias Ixway.LocalInference.{Control, Evidence, Grant}
  alias Ixway.Repo

  @doc "Replays arrival and capacity variants against a current owner-authorized grant."
  @spec for_grant(term(), String.t(), [map()], [map()]) :: tuple()
  def for_grant(scope, id, arrivals, variants) do
    with :ok <- Control.owner(scope),
         {:ok, id} <- Ecto.UUID.cast(id),
         %Grant{withdrawn_at: nil} = grant <- Repo.get(Grant, id),
         true <- DateTime.compare(DateTime.utc_now(), grant.expires_at) == :lt,
         :ok <- Evidence.validate(grant.payload),
         {:ok, %{active: 0, uncertain: 0}} <- Authority.resource_summary(grant.resource_key),
         {:ok, backend} <- Registry.backend(grant.payload["backend"]),
         profile <- Backend.model_profile(backend, grant.payload["model"]),
         %{state: :current, schema_version: 2} <-
           Calibration.status(profile, backend, grant.payload["model"]) do
      replay(profile, grant.payload, arrivals, variants)
    else
      {:error, _} = error -> error
      _ -> {:error, :current_grant_and_calibration_required}
    end
  end

  @doc "Pure offline replay of a supplied packet; it cannot qualify its own inputs."
  @spec replay(map(), map(), [map()], [map()]) :: tuple()
  def replay(profile, subject, arrivals, variants) do
    with :ok <- subject_valid(subject),
         :ok <- validate(arrivals, variants),
         evidence <- CalibrationV2.validate_evidence!(profile["calibration"]) do
      rows = Enum.map(variants, &variant(profile, evidence, subject, arrivals, &1))

      {:ok,
       %{
         version: 1,
         source: "assumption_bound_engine_phase_scenario",
         profile_fingerprint: Contract.digest(profile),
         subject:
           Map.take(subject, ~w(deployment_fingerprint treatment_fingerprint evidence_ref)),
         offered: length(arrivals),
         scenarios: rows,
         quality: :not_resimulated,
         hardware_charging: :unpriced,
         caveats: [
           "Rates are engine-phase calibration medians, not a completion guarantee or measured GPU utilization.",
           "Additional replicas assume independent physical resources with equivalent qualified deployments; this grants no capacity.",
           "Direct-client competition and uncertain initial work have unknown forecasts; no cloud rescue is assumed."
         ]
       }}
    end
  rescue
    _ in [
      ArgumentError,
      KeyError,
      BadMapError,
      ArithmeticError,
      Protocol.UndefinedError,
      FunctionClauseError
    ] ->
      {:error, :invalid_scenario_packet}
  end

  defp subject_valid(subject) when is_map(subject) do
    values = [
      integer?(subject["max_output_tokens"], 1, 4096),
      integer?(subject["context_tokens"], 1, 262_144),
      integer?(subject["template_reserve_tokens"], 1, 16_384),
      is_list(subject["request_digests"])
    ]

    if Enum.all?(values) and length(subject["request_digests"]) in 1..128,
      do: :ok,
      else: {:error, :invalid_scenario_packet}
  end

  defp subject_valid(_), do: {:error, :invalid_scenario_packet}

  defp validate(arrivals, variants) when is_list(arrivals) and is_list(variants) do
    valid =
      length(arrivals) in 1..2000 and length(variants) in 1..8 and
        Enum.all?(arrivals, &valid_arrival?/1) and
        length(Enum.uniq_by(arrivals, & &1["id"])) == length(arrivals) and
        Enum.all?(variants, &valid_variant?/1)

    if valid, do: :ok, else: {:error, :invalid_scenario_packet}
  end

  defp validate(_, _), do: {:error, :invalid_scenario_packet}

  defp valid_arrival?(row) when is_map(row) do
    Enum.all?([
      Map.keys(row) --
        ~w(id session request_digest arrival_ms deadline_ms input_tokens output_tokens state portable parent_id final) ==
        [],
      text?(row["id"]),
      text?(row["session"]),
      text?(row["request_digest"]),
      integer?(row["arrival_ms"], 0, 86_400_000),
      integer?(row["deadline_ms"], 1, 3_600_000),
      integer?(row["input_tokens"], 1, 262_144),
      integer?(row["output_tokens"], 1, 4096),
      row["state"] in ["warm", "cold"],
      row["portable"] in [true, false],
      is_nil(row["parent_id"]) or text?(row["parent_id"]),
      row["final"] in [nil, true, false]
    ])
  end

  defp valid_arrival?(_), do: false

  defp valid_variant?(row) when is_map(row) do
    Enum.all?([
      Map.keys(row) --
        ~w(replicas initial_idle direct_clients uncertain_work model context_tokens concurrency) ==
        [],
      integer?(row["replicas"], 0, 8),
      row["initial_idle"] in [true, false],
      row["direct_clients"] in [true, false],
      row["uncertain_work"] in [true, false],
      is_nil(row["context_tokens"]) or integer?(row["context_tokens"], 1, 262_144),
      is_nil(row["concurrency"]) or integer?(row["concurrency"], 1, 64)
    ])
  end

  defp valid_variant?(_), do: false
  defp integer?(v, low, high), do: is_integer(v) and v >= low and v <= high
  defp text?(v), do: is_binary(v) and byte_size(v) in 1..255

  defp variant(profile, evidence, subject, arrivals, options) do
    queues = List.duplicate(0, options["replicas"])
    ordered = Enum.sort_by(arrivals, & &1["arrival_ms"])

    {rows, _} =
      Enum.map_reduce(ordered, {queues, %{}}, fn row, state ->
        schedule(row, state, profile, evidence, subject, options)
      end)

    completed = Enum.filter(rows, &(&1.state == :forecast_completed))
    met = Enum.count(completed, & &1.slo_met)
    finals = Enum.filter(rows, & &1.final)

    %{
      assumptions: options,
      rows: rows,
      offered: length(rows),
      forecast_completed: length(completed),
      excluded:
        Enum.frequencies_by(Enum.reject(rows, &(&1.state == :forecast_completed)), & &1.reason),
      slo_met: met,
      slo_denominator: length(rows),
      slo_lower_bound: met / length(rows),
      final_requests: length(finals),
      final_slo_met: Enum.count(finals, &(&1.state == :forecast_completed and &1.slo_met)),
      cash_saving_usd: nil,
      physical_utilization: :unknown
    }
  end

  defp schedule(row, {queues, parents}, profile, evidence, subject, options) do
    reason = exclusion(row, parents, evidence, subject, options)

    if reason do
      result = %{
        id: row["id"],
        session: row["session"],
        state: :unknown,
        reason: reason,
        final: row["final"] == true
      }

      {result, {queues, Map.put(parents, row["id"], result)}}
    else
      schedule_known(row, queues, parents, profile)
    end
  end

  defp schedule_known(row, queues, parents, profile) do
    duration = duration(row, profile)

    if is_number(duration) do
      {available, index} = queues |> Enum.with_index() |> Enum.min()
      parent = parents[row["parent_id"]]
      ready = max(row["arrival_ms"], if(parent, do: parent.finish_ms, else: 0))
      start = max(ready, available)
      finish = start + duration

      result = %{
        id: row["id"],
        session: row["session"],
        state: :forecast_completed,
        final: row["final"] == true,
        start_ms: start,
        finish_ms: finish,
        slo_met: finish - row["arrival_ms"] <= row["deadline_ms"]
      }

      {result, {List.replace_at(queues, index, finish), Map.put(parents, row["id"], result)}}
    else
      result = %{
        id: row["id"],
        session: row["session"],
        state: :unknown,
        reason: :cold_load_unknown,
        final: row["final"] == true
      }

      {result, {queues, Map.put(parents, row["id"], result)}}
    end
  end

  defp exclusion(row, parents, evidence, subject, options) do
    resource_reason(options, subject) || operating_reason(options, subject) ||
      request_reason(row, parents, evidence, constrained_subject(subject, options))
  end

  defp constrained_subject(subject, %{"context_tokens" => limit}),
    do: Map.put(subject, "context_tokens", min(limit, subject["context_tokens"]))

  defp constrained_subject(subject, _), do: subject

  defp operating_reason(options, subject) do
    cond do
      options["concurrency"] not in [nil, 1] ->
        :concurrency_not_qualified

      is_integer(options["context_tokens"]) and
          options["context_tokens"] > subject["context_tokens"] ->
        :context_not_qualified

      true ->
        nil
    end
  end

  defp resource_reason(options, subject) do
    cond do
      options["direct_clients"] -> :direct_work_unknown
      options["uncertain_work"] or not options["initial_idle"] -> :initial_work_unknown
      options["replicas"] == 0 -> :no_local_capacity
      options["model"] not in [nil, subject["model"]] -> :model_not_qualified
      true -> nil
    end
  end

  defp request_reason(row, parents, evidence, subject) do
    request = Map.put(row, "concurrency", 1)

    cond do
      not row["portable"] -> :state_owner_not_replayed
      row["request_digest"] not in subject["request_digests"] -> :task_not_qualified
      not parent_ready?(row, parents) -> :parent_unfinished_or_unknown
      not envelope?(row, subject) -> :outside_granted_envelope
      not CalibrationV2.supports?(evidence, request) -> :outside_measured_stratum
      true -> nil
    end
  end

  defp parent_ready?(%{"parent_id" => id, "session" => session}, parents) when is_binary(id),
    do: match?(%{state: :forecast_completed, session: ^session}, parents[id])

  defp parent_ready?(_, _), do: true

  defp envelope?(row, subject),
    do:
      row["output_tokens"] <= subject["max_output_tokens"] and
        row["input_tokens"] + row["output_tokens"] + subject["template_reserve_tokens"] <=
          subject["context_tokens"]

  defp duration(row, profile) do
    load = if row["state"] == "warm", do: 0, else: profile["load_ms"]

    if is_number(load),
      do:
        load + row["input_tokens"] * 1000 / profile["prefill_tps"] +
          row["output_tokens"] * 1000 / profile["decode_tps"]
  end
end
