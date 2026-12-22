defmodule Ixway.Fleet.Calibration do
  @moduledoc """
  Imports bounded, operator-supplied engine measurements into profile proposals.

  This module performs no inference, starts no application, writes no settings,
  and assigns no model quality. A proposal needs an explicit operator save. Its
  evidence describes reported measurements, not independently verified hardware.

  The JSON v1 document contains `schema_version`, `source_ref`, `identity` and
  `samples`. Obtain the identity with `identity/2` after declaring artifact,
  quantization, context and resource identities. Each sample requires a unique
  `id`, UTC `observed_at`, `input_tokens`, `output_tokens`, positive engine-phase
  `prefill_ms` and `decode_ms`, `concurrency`, `state` (`cold` or `warm`),
  `cache_state: "uncached"`, `token_source` (`engine` or `provider_usage`) and
  `timing_source: "engine"`. Cold samples also require measured `load_ms`.

  Client TTFT includes queueing and transport and cannot identify engine prefill;
  estimated tokens and cached prompts cannot establish uncached phase rates.
  The proposal therefore refuses those bases. Durations must refer to the same
  token counts, exclude load/queue time, and describe a completed generation.

  Coverage crosses prompt size (short <= 2,048 tokens), output size (short <=
  256 tokens), serial/concurrent work and cold/warm weights. Rates use the
  minimum of each represented stratum's lower quartile, and cold load uses the
  90th percentile. These are conservative summaries, not confidence bounds or
  SLO guarantees. Missing strata and small samples remain visible as warnings.
  Freshness starts at the oldest included sample so a recent outlier cannot
  refresh an old corpus. Deployment and numeric-profile fingerprints expose
  drift, including a manual edit that leaves imported metadata attached. A
  canonical sample digest identifies the imported corpus without retaining it.
  """

  alias Ixway.Fleet.CalibrationV2

  @max_bytes 1_048_576
  @max_samples 2_048
  @default_age_seconds 7 * 24 * 60 * 60
  @estimator "stratum_p25_phase_rates_p90_cold_load_v1"
  @identity_fields ~w(backend_id model engine base_url resource_group replica_group deployment_revision artifact_revision quantization context_tokens workload_scope max_parallel)
  @document_fields ~w(schema_version source_ref identity samples)
  @sample_fields ~w(id observed_at input_tokens output_tokens prefill_ms decode_ms load_ms concurrency state cache_state token_source timing_source)
  @evidence_fields ~w(schema_version fingerprint profile_fingerprint sample_fingerprint identity source_ref sample_count first_observed_at last_observed_at expires_at estimator token_basis timing_basis coverage warnings)
  @warnings ~w(incomplete_strata small_sample cold_load_unmeasured)
  @profile_fingerprint_fields ~w(prefill_tps decode_tps load_ms source_ref)
  @strata for prompt <- ~w(short long),
              output <- ~w(short long),
              concurrency <- ~w(serial concurrent),
              state <- ~w(cold warm),
              do: Enum.join([prompt, output, concurrency, state], ":")

  @doc "Maximum bytes accepted by the offline JSON import boundary."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "A deployment-bound import template; its empty sample list cannot be proposed."
  @spec template(backend :: map(), model :: String.t(), opts :: keyword()) :: map()
  def template(backend, model, opts \\ []) do
    %{
      "schema_version" => 1,
      "source_ref" => Keyword.get(opts, :source_ref, "replace-with-measurement-reference"),
      "identity" => identity(backend, model),
      "samples" => []
    }
  end

  @doc "Decodes bounded JSON without echoing measurement data in an error."
  @spec decode(json :: binary()) :: {:ok, map()} | {:error, String.t()}
  def decode(json) do
    {:ok, document!(json)}
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @doc "Deployment facts that a measurement import must match before saving."
  @spec identity(backend :: map(), model :: String.t()) :: map()
  def identity(backend, model) do
    profile = Map.get(Map.get(backend, :model_profiles) || %{}, model, %{})
    telemetry = Map.get(backend, :telemetry) || %{}

    %{
      "backend_id" => Map.get(backend, :id),
      "model" => model,
      "engine" => string_value(Map.get(backend, :engine)),
      "base_url" => Map.get(backend, :base_url),
      "resource_group" => Map.get(backend, :resource_group),
      "replica_group" => Map.get(backend, :replica_group),
      "deployment_revision" => Map.get(backend, :deployment_revision),
      "artifact_revision" => profile["revision"],
      "quantization" => profile["quantization"],
      "context_tokens" => profile["context_tokens"],
      "workload_scope" => telemetry["workload_scope"] || "shared",
      "max_parallel" => Map.get(backend, :max_parallel)
    }
  end

  @doc "Validates a JSON document and produces an inert profile proposal."
  @spec propose(document :: binary() | map(), opts :: keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def propose(document, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    age = Keyword.get(opts, :max_age_seconds, @default_age_seconds)
    bounded_integer!(age, 3_600, 30 * 24 * 60 * 60, "max_age_seconds")
    document = document!(document)

    if document["schema_version"] == 2 do
      CalibrationV2.propose(document, opts)
    else
      identity = identity!(document["identity"])
      source = string!(document["source_ref"], 512, "source_ref")
      samples = samples!(document["samples"], identity, now)
      {:ok, proposal(identity, source, samples, age)}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  @doc "Validates the exact bounded evidence metadata saved with a profile."
  @spec validate_evidence!(evidence :: map()) :: map()
  def validate_evidence!(%{"schema_version" => 2} = evidence),
    do: CalibrationV2.validate_evidence!(evidence)

  def validate_evidence!(evidence) do
    evidence = object!(evidence, @evidence_fields, @evidence_fields, "calibration")
    exact!(evidence["schema_version"], 1, "calibration.schema_version")
    identity = identity!(evidence["identity"])
    digest!(evidence["fingerprint"], "calibration.fingerprint")
    digest!(evidence["profile_fingerprint"], "calibration.profile_fingerprint")
    digest!(evidence["sample_fingerprint"], "calibration.sample_fingerprint")
    exact!(evidence["fingerprint"], fingerprint(identity), "calibration.fingerprint")
    string!(evidence["source_ref"], 512, "calibration.source_ref")
    count = bounded_integer!(evidence["sample_count"], 1, @max_samples, "sample_count")
    evidence_interval!(evidence)
    exact!(evidence["estimator"], @estimator, "calibration.estimator")
    exact!(evidence["token_basis"], "measured", "calibration.token_basis")
    exact!(evidence["timing_basis"], "engine_phase", "calibration.timing_basis")
    coverage = evidence_coverage!(evidence["coverage"], count)
    evidence_warnings!(evidence["warnings"], coverage, count)
    evidence
  end

  defp evidence_interval!(evidence) do
    first = datetime!(evidence["first_observed_at"], "first_observed_at")
    last = datetime!(evidence["last_observed_at"], "last_observed_at")
    expires = datetime!(evidence["expires_at"], "expires_at")
    age = DateTime.diff(expires, first, :second)

    unless DateTime.compare(first, last) != :gt and age in 3_600..2_592_000,
      do: raise(ArgumentError, "calibration timestamps are inconsistent")
  end

  defp evidence_coverage!(coverage, count) do
    coverage = object!(coverage, @strata, @strata, "calibration.coverage")

    for {key, value} <- coverage,
        do: bounded_integer!(value, 0, @max_samples, "coverage.#{key}")

    unless Enum.sum(Map.values(coverage)) == count,
      do: raise(ArgumentError, "calibration coverage must account for every sample")

    coverage
  end

  defp evidence_warnings!(warnings, coverage, count) do
    unless is_list(warnings) and length(warnings) <= length(@warnings) and
             Enum.uniq(warnings) == warnings and Enum.all?(warnings, &(&1 in @warnings)),
           do: raise(ArgumentError, "calibration warnings must be bounded known values")

    unless warnings == coverage_warnings(coverage, count),
      do: raise(ArgumentError, "calibration warnings must disclose sample coverage")
  end

  @doc "Checks freshness and drift without treating a manual declaration as measured."
  @spec status(profile :: map(), backend :: map(), model :: String.t(), opts :: keyword()) ::
          map()
  def status(profile, backend, model, opts \\ []) do
    case profile["calibration"] do
      nil -> %{state: :unverified, reason: :manual_declaration}
      evidence -> evidence_status(profile, backend, model, evidence, opts)
    end
  end

  defp evidence_status(profile, backend, model, evidence, opts) do
    evidence = validate_evidence!(evidence)
    current = identity(backend, model)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    expires = datetime!(evidence["expires_at"], "expires_at")
    last = datetime!(evidence["last_observed_at"], "last_observed_at")

    cond do
      deployment_changed?(evidence, backend, model) ->
        %{state: :drifted, reason: :deployment_changed}

      current != evidence["identity"] ->
        %{state: :drifted, reason: :deployment_changed}

      profile_fingerprint(profile) != evidence["profile_fingerprint"] or
          profile["source_ref"] != evidence["source_ref"] ->
        %{state: :drifted, reason: :profile_changed}

      DateTime.compare(last, now) == :gt ->
        %{state: :unverified, reason: :future_measurement}

      DateTime.compare(now, expires) != :lt ->
        %{state: :stale, reason: :expired, expires_at: evidence["expires_at"]}

      true ->
        status = %{
          state: :current,
          reason: :matching_evidence,
          sample_count: evidence["sample_count"],
          warnings: evidence["warnings"],
          expires_at: evidence["expires_at"]
        }

        if evidence["schema_version"] == 2 do
          domain = %{
            "envelope" => evidence["envelope"],
            "strata" =>
              Map.new(evidence["strata"], fn {key, stats} -> {key, Map.take(stats, ["count"])} end)
          }

          Map.merge(status, %{schema_version: 2, domain: domain})
        else
          status
        end
    end
  rescue
    _error in ArgumentError -> %{state: :unverified, reason: :invalid_evidence}
  end

  defp deployment_changed?(%{"schema_version" => 2} = evidence, backend, model),
    do: CalibrationV2.deployment(backend, model) != evidence["deployment_fingerprint"]

  defp deployment_changed?(_, _, _), do: false

  defp proposal(identity, source, samples, age) do
    strata = Enum.group_by(samples, &stratum/1)
    coverage = Map.new(@strata, &{&1, length(Map.get(strata, &1, []))})
    timestamps = Enum.map(samples, &datetime!(&1["observed_at"], "observed_at"))
    first = Enum.min_by(timestamps, &DateTime.to_unix(&1, :microsecond))
    last = Enum.max_by(timestamps, &DateTime.to_unix(&1, :microsecond))
    cold = Enum.filter(samples, &(&1["state"] == "cold"))

    profile = %{
      "revision" => identity["artifact_revision"],
      "quantization" => identity["quantization"],
      "context_tokens" => identity["context_tokens"],
      "prefill_tps" => rate(strata, "input_tokens", "prefill_ms"),
      "decode_tps" => rate(strata, "output_tokens", "decode_ms"),
      "source_ref" => source
    }

    profile =
      if cold == [],
        do: profile,
        else: Map.put(profile, "load_ms", percentile(Enum.map(cold, & &1["load_ms"]), 0.9))

    warnings = coverage_warnings(coverage, length(samples))

    evidence = %{
      "schema_version" => 1,
      "fingerprint" => fingerprint(identity),
      "profile_fingerprint" => profile_fingerprint(profile),
      "sample_fingerprint" => sample_fingerprint(samples),
      "identity" => identity,
      "source_ref" => source,
      "sample_count" => length(samples),
      "first_observed_at" => DateTime.to_iso8601(first),
      "last_observed_at" => DateTime.to_iso8601(last),
      "expires_at" => first |> DateTime.add(age, :second) |> DateTime.to_iso8601(),
      "estimator" => @estimator,
      "token_basis" => "measured",
      "timing_basis" => "engine_phase",
      "coverage" => coverage,
      "warnings" => warnings
    }

    %{
      "schema_version" => 1,
      "activation" => "proposal_only",
      "identity" => identity,
      "profile" => Map.put(profile, "calibration", evidence),
      "warnings" => warnings
    }
  end

  defp document!(document) when is_binary(document) and byte_size(document) <= @max_bytes do
    unless bounded_json_depth?(document, 0, false, false),
      do: raise(ArgumentError, "measurement document exceeds nesting bounds")

    case Jason.decode(document) do
      {:ok, parsed} -> document!(parsed)
      {:error, _reason} -> raise ArgumentError, "measurement document must be valid JSON"
    end
  end

  defp document!(document) when is_map(document) do
    unless is_integer(term_budget(document, 0, @max_bytes)),
      do: raise(ArgumentError, "measurement document exceeds nesting or collection bounds")

    unless byte_size(Jason.encode!(document)) <= @max_bytes,
      do: raise(ArgumentError, "measurement document exceeds #{@max_bytes} bytes")

    fields =
      if document["schema_version"] == 2,
        do: @document_fields ++ ~w(envelope deployment_fingerprint),
        else: @document_fields

    document = object!(document, fields, fields, "measurement document")

    unless document["schema_version"] in [1, 2],
      do: raise(ArgumentError, "unsupported calibration schema_version")

    document
  end

  defp document!(_document),
    do: raise(ArgumentError, "measurement document must be a bounded JSON object")

  defp identity!(identity) do
    identity = object!(identity, @identity_fields, @identity_fields, "identity")

    for field <- @identity_fields -- ~w(context_tokens max_parallel),
        do: string!(identity[field], if(field == "base_url", do: 2_048, else: 512), field)

    bounded_integer!(identity["context_tokens"], 1, 10_000_000, "context_tokens")

    if not is_nil(identity["max_parallel"]),
      do: bounded_integer!(identity["max_parallel"], 1, 1_000_000, "max_parallel")

    unless identity["workload_scope"] in ["shared", "gateway_only"],
      do: raise(ArgumentError, "identity.workload_scope must be shared or gateway_only")

    serving_endpoint!(identity["base_url"])
    identity
  end

  defp serving_endpoint!(url) do
    case URI.new(url) do
      {:ok, uri}
      when uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
             is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) ->
        :ok

      _invalid ->
        raise ArgumentError, "identity.base_url must not contain credentials or query data"
    end
  end

  defp samples!(samples, identity, now)
       when is_list(samples) and length(samples) in 1..@max_samples do
    samples = Enum.map(samples, &sample!(&1, identity["context_tokens"], now))
    ids = Enum.map(samples, & &1["id"])

    unless length(Enum.uniq(ids)) == length(ids),
      do: raise(ArgumentError, "sample ids must be unique")

    samples
  end

  defp samples!(_samples, _identity, _now),
    do: raise(ArgumentError, "samples must contain 1..#{@max_samples} measurements")

  defp sample!(sample, context, now) do
    sample = object!(sample, @sample_fields, @sample_fields -- ["load_ms"], "sample")
    string!(sample["id"], 128, "sample.id")
    observed = datetime!(sample["observed_at"], "sample.observed_at")

    if DateTime.compare(observed, now) == :gt,
      do: raise(ArgumentError, "sample.observed_at cannot be in the future")

    input = bounded_integer!(sample["input_tokens"], 1, context, "input_tokens")
    output = bounded_integer!(sample["output_tokens"], 1, context, "output_tokens")

    if input + output > context,
      do: raise(ArgumentError, "sample token counts exceed the declared context")

    bounded_number!(sample["prefill_ms"], 0.001, 3_600_000, "prefill_ms")
    bounded_number!(sample["decode_ms"], 0.001, 3_600_000, "decode_ms")
    bounded_integer!(sample["concurrency"], 1, 1_000_000, "concurrency")

    unless sample["state"] in ["cold", "warm"],
      do: raise(ArgumentError, "sample.state must be cold or warm")

    if sample["state"] == "cold" or Map.has_key?(sample, "load_ms"),
      do: bounded_number!(sample["load_ms"], 0, 3_600_000, "load_ms")

    unless sample["token_source"] in ["engine", "provider_usage"],
      do: raise(ArgumentError, "sample token counts must be measured by the engine or provider")

    exact!(sample["cache_state"], "uncached", "sample.cache_state")
    exact!(sample["timing_source"], "engine", "sample.timing_source")

    for {tokens, millis} <- [{input, sample["prefill_ms"]}, {output, sample["decode_ms"]}],
        do: bounded_number!(tokens * 1_000 / millis, 0.001, 100_000_000, "phase rate")

    sample
  end

  defp rate(strata, token_field, time_field) do
    strata
    |> Enum.map(fn {_stratum, samples} ->
      samples
      |> Enum.map(&(&1[token_field] * 1_000 / &1[time_field]))
      |> percentile(0.25)
    end)
    |> Enum.min()
  end

  defp percentile(values, fraction) do
    sorted = Enum.sort(values)
    Enum.at(sorted, max(ceil(length(sorted) * fraction) - 1, 0))
  end

  defp stratum(sample) do
    Enum.join(
      [
        if(sample["input_tokens"] <= 2_048, do: "short", else: "long"),
        if(sample["output_tokens"] <= 256, do: "short", else: "long"),
        if(sample["concurrency"] == 1, do: "serial", else: "concurrent"),
        sample["state"]
      ],
      ":"
    )
  end

  defp coverage_warnings(coverage, count) do
    []
    |> warning(Enum.any?(Map.values(coverage), &(&1 < 3)), "incomplete_strata")
    |> warning(count < 50, "small_sample")
    |> warning(
      Enum.all?(coverage, fn {key, value} -> not String.ends_with?(key, ":cold") or value == 0 end),
      "cold_load_unmeasured"
    )
  end

  defp warning(warnings, true, value), do: warnings ++ [value]
  defp warning(warnings, false, _value), do: warnings

  defp fingerprint(identity), do: digest(Enum.map(@identity_fields, &identity[&1]))

  defp profile_fingerprint(profile),
    do: digest(Enum.map(@profile_fingerprint_fields, &canonical_profile_value(profile, &1)))

  defp canonical_profile_value(profile, field) when field in ~w(prefill_tps decode_tps load_ms) do
    case profile[field] do
      value when is_number(value) -> value * 1.0
      value -> value
    end
  end

  defp canonical_profile_value(profile, field), do: profile[field]

  defp sample_fingerprint(samples) do
    samples
    |> Enum.sort_by(& &1["id"])
    |> Enum.map(fn sample -> Enum.map(@sample_fields, &sample[&1]) end)
    |> digest()
  end

  defp digest(values),
    do: :crypto.hash(:sha256, Jason.encode!(values)) |> Base.encode16(case: :lower)

  defp digest!(value, label) do
    unless is_binary(value) and byte_size(value) == 64 and
             Regex.match?(~r/\A[0-9a-f]{64}\z/, value),
           do: raise(ArgumentError, "#{label} must be a lowercase SHA-256 digest")
  end

  defp datetime!(value, label) when is_binary(value) and byte_size(value) <= 64 do
    case DateTime.from_iso8601(value) do
      {:ok, date, 0} -> date
      _invalid -> raise ArgumentError, "#{label} must be an ISO-8601 UTC timestamp"
    end
  end

  defp datetime!(_value, label), do: raise(ArgumentError, "#{label} must be a UTC timestamp")

  defp object!(value, allowed, required, label) when is_map(value) do
    unless map_size(value) <= length(allowed) and Enum.all?(Map.keys(value), &(&1 in allowed)) and
             Enum.all?(required, &Map.has_key?(value, &1)),
           do: raise(ArgumentError, "#{label} has missing or unknown fields")

    value
  end

  defp object!(_value, _allowed, _required, label),
    do: raise(ArgumentError, "#{label} must be an object")

  defp string!(value, limit, label) do
    unless is_binary(value) and byte_size(value) in 1..limit and String.valid?(value) and
             String.trim(value) == value,
           do: raise(ArgumentError, "#{label} must be a bounded nonempty string")

    value
  end

  defp bounded_integer!(value, low, high, label) do
    unless is_integer(value) and value >= low and value <= high,
      do: raise(ArgumentError, "#{label} must be an integer between #{low} and #{high}")

    value
  end

  defp bounded_number!(value, low, high, label) do
    unless is_number(value) and value >= low and value <= high,
      do: raise(ArgumentError, "#{label} must be between #{low} and #{high}")

    value
  end

  defp exact!(value, expected, label) do
    unless value == expected, do: raise(ArgumentError, "#{label} must equal #{inspect(expected)}")
  end

  defp string_value(value) when is_atom(value), do: Atom.to_string(value)
  defp string_value(value), do: value

  defp term_budget(_value, depth, budget) when depth > 5 or budget < 0, do: :invalid

  defp term_budget(value, depth, budget) when is_map(value) and map_size(value) <= 32 do
    Enum.reduce_while(value, budget - 2, fn {key, item}, remaining ->
      if is_binary(key) and String.valid?(key) do
        budget_step(term_budget(item, depth + 1, remaining - byte_size(key) - 4))
      else
        {:halt, :invalid}
      end
    end)
  end

  defp term_budget(value, depth, budget) when is_list(value) and length(value) <= @max_samples do
    Enum.reduce_while(value, budget - 2, fn item, remaining ->
      budget_step(term_budget(item, depth + 1, remaining - 1))
    end)
  end

  defp term_budget(value, _depth, budget) when is_binary(value) do
    if String.valid?(value), do: budget - byte_size(value) - 2, else: :invalid
  end

  defp term_budget(value, _depth, budget)
       when is_number(value) or is_boolean(value) or is_nil(value),
       do: budget - 32

  defp term_budget(_value, _depth, _budget), do: :invalid
  defp budget_step(budget) when is_integer(budget) and budget >= 0, do: {:cont, budget}
  defp budget_step(_budget), do: {:halt, :invalid}

  defp bounded_json_depth?(_json, depth, _string, _escape) when depth > 6, do: false
  defp bounded_json_depth?(<<>>, _depth, _string, _escape), do: true

  defp bounded_json_depth?(<<_char, rest::binary>>, depth, true, true),
    do: bounded_json_depth?(rest, depth, true, false)

  defp bounded_json_depth?(<<?\\, rest::binary>>, depth, true, false),
    do: bounded_json_depth?(rest, depth, true, true)

  defp bounded_json_depth?(<<?", rest::binary>>, depth, string, false),
    do: bounded_json_depth?(rest, depth, not string, false)

  defp bounded_json_depth?(<<char, rest::binary>>, depth, false, false) when char in [?{, ?[],
    do: bounded_json_depth?(rest, depth + 1, false, false)

  defp bounded_json_depth?(<<char, rest::binary>>, depth, false, false) when char in [?}, ?]],
    do: bounded_json_depth?(rest, depth - 1, false, false)

  defp bounded_json_depth?(<<_char, rest::binary>>, depth, string, escape),
    do: bounded_json_depth?(rest, depth, string, escape)
end
