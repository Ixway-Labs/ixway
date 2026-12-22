defmodule Ixway.Fleet.CalibrationV2 do
  @moduledoc """
  Imported engine-phase calibration for a declared subset of the workload.
  Missing cold/concurrent strata remain excluded. Three samples per required
  stratum establish coverage, not a statistical confidence bound. Holdout
  diagnostics retain every offered sample and reject training-ID overlap.
  """
  alias Ixway.Fleet.Calibration
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Qualification.{Contract, Identity}

  @fields ~w(input_tokens output_tokens concurrency states)
  @v1_fields ~w(schema_version fingerprint profile_fingerprint sample_fingerprint identity source_ref sample_count first_observed_at last_observed_at expires_at estimator token_basis timing_basis coverage warnings)
  @extra_fields ~w(envelope strata training_ids deployment_fingerprint envelope_fingerprint)

  @doc "Fingerprints the deployment without the calibration values being estimated."
  @spec deployment(map(), String.t()) :: String.t()
  def deployment(backend, model) do
    backend = Backend.normalize(backend)
    profile = Map.get(Map.get(backend, :model_profiles) || %{}, model, %{})
    profile = Map.drop(profile, ~w(prefill_tps decode_tps load_ms source_ref calibration))
    backend = Map.put(backend, :model_profiles, %{model => profile})
    Identity.deployment(backend, model)
  end

  @doc "Builds a calibration input template for one backend and model."
  @spec template(map(), String.t()) :: map()
  def template(backend, model) do
    Calibration.template(backend, model)
    |> Map.merge(%{
      "schema_version" => 2,
      "deployment_fingerprint" => deployment(backend, model),
      "envelope" => %{
        "input_tokens" => [1, 2048],
        "output_tokens" => [1, 256],
        "concurrency" => [1, 1],
        "states" => ["warm"]
      }
    })
  end

  @doc "Checks the workload envelope and deployment fingerprint before deriving a calibration proposal."
  @spec propose(map(), keyword()) :: tuple()
  def propose(document, opts) do
    envelope = envelope!(document["envelope"])
    context!(envelope, document["identity"])
    digest!(document["deployment_fingerprint"])

    base =
      Map.take(document, ~w(schema_version source_ref identity samples))
      |> Map.put("schema_version", 1)

    with {:ok, proposal} <- Calibration.propose(base, opts) do
      samples = document["samples"]

      unless Enum.all?(samples, &inside?(envelope, &1)),
        do: raise(ArgumentError, "samples fall outside the declared envelope")

      strata =
        samples |> Enum.group_by(&stratum/1) |> Map.new(fn {key, rows} -> {key, stats(rows)} end)

      evidence =
        proposal["profile"]["calibration"]
        |> Map.merge(%{
          "schema_version" => 2,
          "envelope" => envelope,
          "strata" => strata,
          "training_ids" => Enum.map(samples, &Contract.digest(&1["id"])),
          "deployment_fingerprint" => document["deployment_fingerprint"],
          "envelope_fingerprint" => Contract.digest({envelope, strata})
        })

      {:ok,
       proposal |> Map.put("schema_version", 2) |> put_in(["profile", "calibration"], evidence)}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @doc "Checks the stored calibration evidence and raises on invalid or unexpected fields."
  @spec validate_evidence!(map()) :: map()
  def validate_evidence!(evidence) do
    unless Enum.sort(Map.keys(evidence)) == Enum.sort(@v1_fields ++ @extra_fields),
      do: raise(ArgumentError, "calibration v2 has missing or unknown fields")

    Calibration.validate_evidence!(Map.take(evidence, @v1_fields) |> Map.put("schema_version", 1))
    envelope = envelope!(evidence["envelope"])
    context!(envelope, evidence["identity"])
    strata = evidence["strata"]

    unless is_map(strata) and map_size(strata) in 1..16,
      do: raise(ArgumentError, "calibration v2 strata must be bounded")

    Enum.each(strata, &validate_stratum!(&1, evidence["coverage"]))

    unless Enum.sum(Enum.map(strata, fn {_, s} -> s["count"] end)) == evidence["sample_count"],
      do: raise(ArgumentError, "calibration v2 strata omit samples")

    validate_training!(evidence)

    digest!(evidence["deployment_fingerprint"])

    unless Contract.digest({envelope, strata}) == evidence["envelope_fingerprint"],
      do: raise(ArgumentError, "calibration v2 envelope fingerprint changed")

    evidence
  end

  defp validate_stratum!({key, stats}, coverage) do
    unless key in Map.keys(coverage) and is_map(stats) and
             Enum.sort(Map.keys(stats)) ==
               ~w(count decode_p25 decode_p50 decode_p75 prefill_p25 prefill_p50 prefill_p75) and
             is_integer(stats["count"]) and stats["count"] == coverage[key] and stats["count"] > 0,
           do: raise(ArgumentError, "calibration v2 stratum coverage is inconsistent")

    Enum.each(Map.keys(stats) -- ["count"], &positive!(stats[&1]))
    Enum.each(~w(prefill decode), &validate_dispersion!(stats, &1))
  end

  defp validate_dispersion!(stats, phase) do
    unless stats[phase <> "_p25"] <= stats[phase <> "_p50"] and
             stats[phase <> "_p50"] <= stats[phase <> "_p75"],
           do: raise(ArgumentError, "calibration v2 dispersion is inconsistent")
  end

  defp validate_training!(evidence) do
    ids = evidence["training_ids"]

    unless is_list(ids) and length(ids) == evidence["sample_count"] and Enum.uniq(ids) == ids,
      do: raise(ArgumentError, "calibration v2 training identity is inconsistent")

    Enum.each(ids, &digest!/1)
  end

  @doc "Classifies a request against the measured workload envelope, preserving unknown inputs."
  @spec domain_state(map(), map()) :: :supported | :outside | :unknown | :insufficient
  def domain_state(evidence, request) do
    known =
      Enum.all?(~w(input_tokens output_tokens concurrency), &is_integer(request[&1])) and
        request["state"] in ["warm", "cold"]

    cond do
      not known ->
        :unknown

      not inside?(evidence["envelope"], request) ->
        :outside

      true ->
        count = get_in(evidence, ["strata", stratum(request), "count"])
        if is_integer(count) and count >= 3, do: :supported, else: :insufficient
    end
  rescue
    _error in [ArgumentError, BadMapError, KeyError] -> :unknown
  end

  @doc "Returns whether the request is inside the supported calibration domain."
  @spec supports?(map(), map()) :: boolean()
  def supports?(evidence, request), do: domain_state(evidence, request) == :supported

  @doc "Compares a calibrated profile against a bounded sample set."
  @spec diagnostics(map(), [map()]) :: {:ok, map()} | {:error, atom()}
  def diagnostics(profile, samples) when is_list(samples) and length(samples) in 1..2048 do
    evidence = validate_evidence!(profile["calibration"])

    holdout = %{
      "schema_version" => 1,
      "source_ref" => evidence["source_ref"],
      "identity" => evidence["identity"],
      "samples" => samples
    }

    case Calibration.propose(holdout) do
      {:ok, _} -> :ok
      {:error, _} -> raise ArgumentError, "invalid held-out engine measurements"
    end

    if Enum.any?(samples, &(Contract.digest(&1["id"]) in evidence["training_ids"])) do
      {:error, :training_overlap}
    else
      rows = Enum.map(samples, &residual(profile, evidence, &1))
      covered = Enum.filter(rows, &is_map/1)

      {:ok,
       %{
         offered: length(samples),
         covered: length(covered),
         excluded: length(samples) - length(covered),
         basis: :engine_phase_sample_disjoint,
         residuals: covered
       }}
    end
  rescue
    _error in [ArgumentError, BadMapError, ArithmeticError] -> {:error, :invalid_holdout}
  end

  def diagnostics(_profile, _samples), do: {:error, :invalid_holdout}

  defp residual(profile, evidence, sample) do
    if supports?(evidence, sample) do
      positive!(sample["prefill_ms"])
      positive!(sample["decode_ms"])

      %{
        id: sample["id"],
        prefill_error_ms:
          sample["input_tokens"] * 1000 / profile["prefill_tps"] - sample["prefill_ms"],
        decode_error_ms:
          sample["output_tokens"] * 1000 / profile["decode_tps"] - sample["decode_ms"]
      }
    else
      :excluded
    end
  end

  defp context!(envelope, identity) do
    unless is_map(identity) and is_integer(identity["context_tokens"]) and
             List.last(envelope["input_tokens"]) + List.last(envelope["output_tokens"]) <=
               identity["context_tokens"],
           do: raise(ArgumentError, "calibration v2 envelope exceeds model context")
  end

  defp envelope!(value) do
    unless is_map(value) and Enum.sort(Map.keys(value)) == Enum.sort(@fields),
      do: raise(ArgumentError, "calibration v2 needs an explicit bounded envelope")

    Enum.each(@fields -- ["states"], &validate_range!(value, &1))

    unless value["states"] in [["warm"], ["cold"], ["cold", "warm"], ["warm", "cold"]],
      do: raise(ArgumentError, "calibration v2 states must be warm/cold")

    value
  end

  defp validate_range!(value, field) do
    limit = if field == "concurrency", do: 1_000_000, else: 10_000_000

    case value[field] do
      [low, high]
      when is_integer(low) and is_integer(high) and low >= 1 and high >= low and high <= limit ->
        :ok

      _ ->
        raise ArgumentError, "invalid calibration v2 #{field} range"
    end
  end

  defp inside?(envelope, sample) when is_map(envelope) and is_map(sample) do
    Enum.all?(~w(input_tokens output_tokens concurrency), fn key ->
      case {envelope[key], sample[key]} do
        {[low, high], n} when is_integer(n) -> n >= low and n <= high
        _ -> false
      end
    end) and sample["state"] in envelope["states"]
  end

  defp inside?(_envelope, _sample), do: false

  defp stratum(sample),
    do:
      Enum.join(
        [
          if(sample["input_tokens"] <= 2048, do: "short", else: "long"),
          if(sample["output_tokens"] <= 256, do: "short", else: "long"),
          if(sample["concurrency"] == 1, do: "serial", else: "concurrent"),
          sample["state"]
        ],
        ":"
      )

  defp stats(rows) do
    Enum.reduce(
      [{"prefill", "input_tokens", "prefill_ms"}, {"decode", "output_tokens", "decode_ms"}],
      %{"count" => length(rows)},
      fn {phase, tokens, millis}, acc ->
        rates = Enum.sort(Enum.map(rows, &(&1[tokens] * 1000 / &1[millis])))

        for {name, fraction} <- [{"p25", 0.25}, {"p50", 0.5}, {"p75", 0.75}], reduce: acc do
          acc ->
            Map.put(
              acc,
              phase <> "_" <> name,
              Enum.at(rates, max(ceil(length(rates) * fraction) - 1, 0))
            )
        end
      end
    )
  end

  defp positive!(n) do
    unless is_number(n) and n > 0 and n <= 100_000_000,
      do: raise(ArgumentError, "invalid positive calibration v2 measurement")
  end

  defp digest!(value) do
    unless is_binary(value) and byte_size(value) == 64 and value =~ ~r/\A[0-9a-f]+\z/,
      do: raise(ArgumentError, "invalid calibration v2 fingerprint")
  end
end
