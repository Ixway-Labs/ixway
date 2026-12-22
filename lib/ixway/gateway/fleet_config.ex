defmodule Ixway.Gateway.FleetConfig do
  @moduledoc """
  Validates bounded, operator-owned fleet declarations before publication.

  Engine type, location, equivalence and physical capacity are independent
  facts. Profiles are measurements or declarations with an optional source
  reference; none of them assigns a model's Light/Standard/Frontier class.
  Telemetry is opt-in and its credentials may only reach the serving origin.
  """

  alias Ixway.Fleet.Calibration
  alias Ixway.Gateway.Backend
  alias Ixway.Gateway.Qualification.Work

  @telemetry_fields ~w(enabled interval_ms stale_ms timeout_ms url adapter workload_scope)
  @profile_fields ~w(context_tokens prefill_tps decode_tps load_ms revision quantization source_ref calibration)
  @adapters ~w(ollama vllm sglang llamacpp trt_llm)
  @cost_fields ~w(idle_watts peak_watts usd_per_kwh capital_usd amortization_months)a

  @doc "Checks the backend's resource declarations, model profiles and telemetry before publication."
  @spec validate_backend!(map()) :: map()
  def validate_backend!(backend) do
    optional_id!(Map.get(backend, :resource_authority), [:qualified_v1], "resource_authority")
    validate_qualification!(backend)

    optional_id!(backend.location, [:local, :cloud, :unknown], "location")

    unless backend.lifecycle in [:ready, :draining, :disabled],
      do: raise(ArgumentError, "unknown lifecycle")

    if not is_nil(backend.max_parallel),
      do: bounded_integer!(backend.max_parallel, 1, 1_000_000, "max_parallel")

    for field <- [:resource_group, :replica_group, :deployment_revision],
        do: optional_string!(Map.get(backend, field), Atom.to_string(field), 256)

    %{
      backend
      | telemetry: telemetry!(backend.telemetry, backend.base_url, backend.engine),
        model_profiles: profiles!(backend.model_profiles),
        cost_model: cost_model!(backend.cost_model)
    }
  end

  defp validate_qualification!(%{resource_authority: :qualified_v1} = backend) do
    if not Backend.local?(backend) or is_nil(backend.resource_group),
      do: raise(ArgumentError, "qualified resource authority requires a local resource_group")

    if length(backend.models) != 1,
      do:
        raise(
          ArgumentError,
          "qualified resource v1 requires one explicit native model per endpoint"
        )

    if not Work.native_backend?(backend),
      do:
        raise(
          ArgumentError,
          "serial qualification requires native OpenAI Chat: choose Provider Custom endpoint, no credentials and no transport adapter before enabling protection"
        )

    :ok
  end

  defp validate_qualification!(_), do: :ok

  defp cost_model!(nil), do: nil

  defp cost_model!(model) when is_map(model) do
    model = Enum.reduce(@cost_fields, model, &normalize_cost_key/2)

    for field <- [:idle_watts, :peak_watts, :usd_per_kwh, :capital_usd] do
      value = Map.get(model, field, Map.get(model, Atom.to_string(field)))
      if not is_nil(value), do: bounded_number!(value, 0, 1.0e12, "cost_model.#{field}")
    end

    months = Map.get(model, :amortization_months, model["amortization_months"])

    if not is_nil(months),
      do: bounded_number!(months, 0.001, 120_000, "cost_model.amortization_months")

    idle = Map.get(model, :idle_watts, model["idle_watts"])
    peak = Map.get(model, :peak_watts, model["peak_watts"])

    if is_number(idle) and is_number(peak) and peak < idle,
      do: raise(ArgumentError, "cost_model.peak_watts must be at least idle_watts")

    model
  end

  defp cost_model!(_model), do: raise(ArgumentError, "cost_model must be an object or null")

  defp normalize_cost_key(key, model) do
    string = Atom.to_string(key)

    if Map.has_key?(model, key) and Map.has_key?(model, string) and model[key] != model[string],
      do: raise(ArgumentError, "conflicting cost_model.#{key} declarations")

    if Map.has_key?(model, string),
      do: model |> Map.delete(string) |> Map.put(key, model[string]),
      else: model
  end

  @doc "Rejects conflicting physical cost declarations on one shared resource."
  @spec validate_groups!([map()]) :: :ok
  @spec validate_groups!([map()], map()) :: :ok
  def validate_groups!(backends, dispatch \\ %{}) do
    backend_ids = MapSet.new(backends, & &1.id)
    validate_protected_endpoints!(backends)

    backends
    |> Enum.reject(&is_nil(Map.get(&1, :resource_group)))
    |> Enum.group_by(& &1.resource_group)
    |> Enum.each(fn {group, members} ->
      key = "resource:" <> group
      validate_group_authority!(members)

      if is_nil(dispatch[key]) and Enum.any?(members, &(not is_nil(dispatch[&1.id]))),
        do:
          raise(
            ArgumentError,
            "resource group #{group}: move routing.dispatch limits to #{key} before assigning the group"
          )

      if length(members) > 64,
        do:
          raise(
            ArgumentError,
            "resource group #{group}: at most 64 endpoints may share one resource"
          )

      if MapSet.member?(backend_ids, "resource:" <> group),
        do:
          raise(ArgumentError, "resource group #{group}: capacity key collides with a backend id")

      costs =
        members
        |> Enum.map(& &1.cost_model)
        |> Enum.reject(&is_nil/1)
        |> Enum.map(&Map.take(&1, @cost_fields))

      if costs != [] and Enum.any?(tl(costs), &(&1 != hd(costs))) do
        raise ArgumentError, "resource group #{group}: hardware cost declarations must agree"
      end

      locations = members |> Enum.map(& &1.location) |> Enum.reject(&is_nil/1) |> Enum.uniq()

      if length(locations) > 1 do
        raise ArgumentError, "resource group #{group}: explicit locations must agree"
      end
    end)

    :ok
  end

  defp validate_protected_endpoints!(backends) do
    protected = Enum.filter(backends, &(Map.get(&1, :resource_authority) == :qualified_v1))

    for guarded <- protected,
        member <- backends,
        endpoint_identity(guarded.base_url) == endpoint_identity(member.base_url) do
      unless member.resource_group == guarded.resource_group and
               Map.get(member, :resource_authority) == :qualified_v1,
             do:
               raise(
                 ArgumentError,
                 "the same serving endpoint must share one qualified resource authority"
               )
    end
  end

  defp validate_group_authority!(members) do
    authorities = Enum.uniq(Enum.map(members, &Map.get(&1, :resource_authority)))

    if :qualified_v1 in authorities and length(Enum.uniq(Enum.map(members, & &1.models))) != 1,
      do:
        raise(
          ArgumentError,
          "qualified resource v1 endpoints must declare the same native model"
        )

    if length(authorities) > 1,
      do:
        raise(
          ArgumentError,
          "resource group resource authority must agree on every endpoint"
        )
  end

  defp endpoint_identity(url) when is_binary(url) do
    uri = URI.parse(url)
    path = (uri.path || "") |> String.trim_trailing("/") |> String.trim_trailing("/v1")
    {uri.scheme, String.downcase(uri.host || ""), uri.port, path}
  end

  defp endpoint_identity(_), do: nil

  defp telemetry!(nil, _base_url, _engine), do: nil

  defp telemetry!(value, base_url, engine) when is_map(value) do
    value = string_keys!(value, @telemetry_fields, "telemetry")
    enabled = Map.get(value, "enabled", false)

    unless is_boolean(enabled), do: raise(ArgumentError, "telemetry.enabled must be boolean")

    interval =
      bounded_integer!(Map.get(value, "interval_ms", 1_000), 250, 60_000, "telemetry.interval_ms")

    stale =
      bounded_integer!(Map.get(value, "stale_ms", 5_000), interval, 300_000, "telemetry.stale_ms")

    timeout =
      bounded_integer!(Map.get(value, "timeout_ms", 2_000), 100, 10_000, "telemetry.timeout_ms")

    adapter = Map.get(value, "adapter", Atom.to_string(engine)) |> adapter_string()
    scope = workload_scope!(Map.get(value, "workload_scope", "shared"))

    if enabled and adapter not in @adapters,
      do: raise(ArgumentError, "telemetry.adapter must name a supported local engine")

    url = Map.get(value, "url")
    optional_string!(url, "telemetry.url", 2_048)

    if enabled or not is_nil(url), do: same_origin!(base_url, url)

    value
    |> Map.put("enabled", enabled)
    |> Map.put("interval_ms", interval)
    |> Map.put("stale_ms", stale)
    |> Map.put("timeout_ms", timeout)
    |> Map.put("adapter", adapter)
    |> Map.put("workload_scope", scope)
  end

  defp telemetry!(_value, _url, _engine),
    do: raise(ArgumentError, "telemetry must be an object or null")

  defp adapter_string(value) when is_atom(value), do: Atom.to_string(value)
  defp adapter_string(value) when is_binary(value), do: value
  defp adapter_string(_value), do: raise(ArgumentError, "telemetry.adapter must be a string")

  defp workload_scope!(scope) when scope in ["shared", "gateway_only"], do: scope
  defp workload_scope!(scope) when scope in [:shared, :gateway_only], do: Atom.to_string(scope)

  defp workload_scope!(_scope),
    do: raise(ArgumentError, "telemetry.workload_scope must be shared or gateway_only")

  defp same_origin!(base_url, custom_url) do
    base = metadata_uri!(base_url)
    custom = metadata_uri!(custom_url || base_url)

    unless {base.scheme, base.host, base.port} == {custom.scheme, custom.host, custom.port} do
      raise ArgumentError, "telemetry.url must use the serving endpoint's origin"
    end
  end

  defp metadata_uri!(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, uri}
      when uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" and
             is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) ->
        uri

      _ ->
        raise ArgumentError, "telemetry requires an HTTP(S) endpoint without URL credentials"
    end
  end

  defp metadata_uri!(_value), do: raise(ArgumentError, "telemetry requires a serving base_url")

  defp profiles!(profiles) when is_map(profiles) and map_size(profiles) <= 500 do
    Map.new(profiles, fn {model, profile} ->
      optional_string!(model, "model profile id", 256)
      if is_nil(model), do: raise(ArgumentError, "model profile id cannot be null")

      {model, profile!(profile)}
    end)
  end

  defp profiles!(_value),
    do: raise(ArgumentError, "model_profiles must be an object of at most 500 profiles")

  defp profile!(profile) when is_map(profile) do
    profile = string_keys!(profile, @profile_fields, "model profile")

    for field <- ~w(revision quantization source_ref),
        do: optional_string!(profile[field], "model profile #{field}", 512)

    if Map.has_key?(profile, "context_tokens"),
      do: bounded_integer!(profile["context_tokens"], 1, 10_000_000, "context_tokens")

    for field <- ~w(prefill_tps decode_tps),
        Map.has_key?(profile, field),
        do: bounded_number!(profile[field], 0.001, 100_000_000, field)

    if Map.has_key?(profile, "load_ms"),
      do: bounded_number!(profile["load_ms"], 0, 3_600_000, "load_ms")

    if Map.has_key?(profile, "calibration"),
      do: Calibration.validate_evidence!(profile["calibration"])

    profile
  end

  defp profile!(_value), do: raise(ArgumentError, "model profile must be an object")

  defp string_keys!(value, fields, label) do
    value =
      Enum.reduce(value, %{}, fn {key, nested}, normalized ->
        key = if(is_atom(key), do: Atom.to_string(key), else: key)

        if Map.has_key?(normalized, key) and normalized[key] != nested,
          do: raise(ArgumentError, "conflicting #{label} fields")

        Map.put(normalized, key, nested)
      end)

    unless Enum.all?(Map.keys(value), &(&1 in fields)),
      do: raise(ArgumentError, "unknown #{label} fields")

    value
  end

  defp optional_id!(nil, _allowed, _label), do: :ok

  defp optional_id!(value, allowed, label) do
    unless value in allowed, do: raise(ArgumentError, "unknown #{label}")
  end

  defp optional_string!(nil, _label, _limit), do: :ok

  defp optional_string!(value, label, limit) do
    unless is_binary(value) and byte_size(value) in 1..limit and String.trim(value) == value,
      do: raise(ArgumentError, "#{label} must be a bounded non-empty string")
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
end
