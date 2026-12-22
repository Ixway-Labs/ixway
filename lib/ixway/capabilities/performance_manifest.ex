defmodule Ixway.Capabilities.PerformanceManifest do
  @moduledoc """
  Public, provider-independent review boundary for external model clustering.

  A version-1 manifest names a generation, evidence source, evaluation/expiry
  timestamps and at most 256 models. Each model supplies an opaque identity and
  revision, a Light/Standard/Frontier tier, confidence, named numeric axes, and
  explicitly approved backend/model bindings. Axes describe upstream evidence;
  this module neither computes tiers nor infers quality from GPU throughput.

  `review/3` returns proposals over existing, concrete model declarations. It
  preserves capability declarations, refuses stale evidence and known artifact
  mismatches, and never changes topology or routing. An operator must review
  proposals through the ordinary audited model editor. Candidate bindings are
  suggestions, not authorization: key, intent, residency and capability policy
  still decide eligibility. No sidecar, application startup or network is needed.
  """

  @root_fields ~w(schema_version generation source_ref evaluated_at expires_at models)
  @model_fields ~w(id revision tier confidence axes targets)
  @axis_fields ~w(name value unit confidence)
  @target_fields ~w(backend model)
  @evidence_fields ~w(schema_version generation source_ref evaluated_at expires_at id revision confidence axes)
  @max_bytes 1_048_576

  @doc "Decodes a bounded JSON manifest without echoing caller content in errors."
  @spec decode(json :: binary()) :: {:ok, map()} | {:error, String.t()}
  def decode(json) when is_binary(json) and byte_size(json) <= @max_bytes do
    case bounded_depth?(json, 0, false, false) && Jason.decode(json) do
      {:ok, value} when is_map(value) -> {:ok, value}
      _ -> {:error, "The model performance manifest must be a JSON object."}
    end
  end

  def decode(_json), do: {:error, "The model performance manifest exceeds 1 MiB."}

  @doc "Validates durable provenance without revoking an operator declaration when evidence expires."
  @spec validate_evidence!(evidence :: map()) :: map()
  def validate_evidence!(evidence) do
    object!(evidence, @evidence_fields, "performance evidence")
    require!(evidence["schema_version"] == 1, "Unsupported performance evidence version.")
    for field <- ~w(generation source_ref id revision), do: text!(evidence[field], 512, field)
    evaluated = timestamp!(evidence["evaluated_at"])
    expires = timestamp!(evidence["expires_at"])
    require!(DateTime.compare(expires, evaluated) == :gt, "Invalid evidence interval.")
    confidence!(evidence["confidence"])
    axes = list!(evidence["axes"], 32, "axes")
    require!(axes != [], "Performance evidence must name an axis.")
    Enum.each(axes, &axis!/1)
    require!(Enum.uniq_by(axes, & &1["name"]) == axes, "Duplicate performance axis.")
    evidence
  end

  @doc "Validates external evidence and returns an explicit, non-publishing proposal."
  @spec review(manifest :: map(), topology :: map(), opts :: keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def review(manifest, topology, opts \\ []) do
    # Imported metadata is an untrusted boundary; errors carry field names only.
    now = Keyword.get(opts, :now, DateTime.utc_now())
    object!(manifest, @root_fields, "manifest")
    require!(manifest["schema_version"] == 1, "Unsupported manifest schema_version.")
    text!(manifest["generation"], 256, "generation")
    text!(manifest["source_ref"], 512, "source_ref")
    evaluated = timestamp!(manifest["evaluated_at"])
    expires = timestamp!(manifest["expires_at"])

    require!(DateTime.compare(evaluated, now) != :gt, "Evaluation is in the future.")
    require!(DateTime.compare(expires, now) == :gt, "Model performance evidence has expired.")
    require!(DateTime.compare(expires, evaluated) == :gt, "Invalid evidence interval.")
    models = list!(manifest["models"], 256, "models")
    require!(models != [], "The manifest must include at least one model.")

    require!(
      Enum.uniq_by(models, &model_identity!/1) == models,
      "Duplicate external model identity and revision."
    )

    rows = Enum.flat_map(models, &review_model!(&1, topology))
    require!(length(rows) <= 256, "A manifest may review at most 256 target bindings.")
    bindings = Enum.map(rows, &{&1["backend"], &1["model"]})
    require!(length(Enum.uniq(bindings)) == length(bindings), "Duplicate model target binding.")

    {:ok,
     %{
       "schema_version" => 1,
       "generation" => manifest["generation"],
       "source_ref" => manifest["source_ref"],
       "evaluated_at" => manifest["evaluated_at"],
       "expires_at" => manifest["expires_at"],
       "activation" => "proposal_only",
       "models" => rows,
       "approved_targets" => Enum.map(rows, &Map.take(&1, @target_fields))
     }}
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  defp model_identity!(model) do
    object!(model, @model_fields, "model")
    {model["id"], model["revision"]}
  end

  defp review_model!(model, topology) do
    object!(model, @model_fields, "model")
    text!(model["id"], 512, "model id")
    text!(model["revision"], 512, "model revision")
    require!(model["tier"] in ~w(light standard frontier), "Unknown model tier.")
    confidence!(model["confidence"])
    axes = list!(model["axes"], 32, "axes")
    require!(axes != [], "A model must name at least one performance axis.")
    Enum.each(axes, &axis!/1)
    require!(Enum.uniq_by(axes, & &1["name"]) == axes, "Duplicate performance axis.")
    targets = list!(model["targets"], 16, "targets")
    require!(targets != [], "A model must name an approved target.")
    Enum.map(targets, &binding!(&1, model, topology))
  end

  defp binding!(target, model, topology) do
    object!(target, @target_fields, "target")
    text!(target["backend"], 256, "target backend")
    text!(target["model"], 512, "target model")
    require!(not String.contains?(target["model"], "*"), "Targets must name exact models.")

    backend = Enum.find(topology["backends"] || [], &(&1["id"] == target["backend"]))
    require!(not is_nil(backend), "Target backend no longer exists.")

    declared =
      Enum.find(topology["declared_capabilities"] || [], fn row ->
        row["backend"] == target["backend"] and row["model"] == target["model"]
      end)

    require!(not is_nil(declared), "Review the target's model inventory and capabilities first.")
    inventory = backend["models"] || []

    require!(
      inventory == [] or target["model"] in inventory,
      "Target model was removed from inventory."
    )

    revision = get_in(backend, ["model_profiles", target["model"], "revision"])

    require!(
      is_nil(revision) or revision == model["revision"],
      "Model artifact revision changed."
    )

    %{
      "backend" => target["backend"],
      "model" => target["model"],
      "class" => model["tier"],
      "previous_class" => declared["class"],
      "capabilities" => declared["capabilities"] || [],
      "evidence" => Map.take(model, ~w(id revision confidence axes)),
      "revision_verified" => not is_nil(revision)
    }
  end

  defp axis!(axis) do
    object!(axis, @axis_fields, "axis")
    text!(axis["name"], 128, "axis name")
    text!(axis["unit"], 64, "axis unit")
    confidence!(axis["confidence"])
    value = axis["value"]
    require!(is_number(value) and abs(value) <= 1.0e12, "Axis value must be a bounded number.")
  end

  defp confidence!(value),
    do: require!(is_number(value) and value >= 0 and value <= 1, "Invalid evidence confidence.")

  defp object!(value, fields, label),
    do:
      require!(
        is_map(value) and map_size(value) == length(fields) and
          Enum.sort(Map.keys(value)) == Enum.sort(fields),
        "Invalid #{label} fields."
      )

  defp list!(value, max, label) do
    require!(is_list(value) and length(value) <= max, "Invalid or oversized #{label}.")
    value
  end

  defp text!(value, max, label),
    do:
      require!(
        is_binary(value) and byte_size(value) in 1..max and String.trim(value) == value,
        "Invalid #{label}."
      )

  defp timestamp!(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> datetime
      _ -> raise ArgumentError, "Evidence timestamps must be ISO 8601 UTC."
    end
  end

  defp timestamp!(_value), do: raise(ArgumentError, "Missing evidence timestamp.")
  defp require!(true, _message), do: :ok
  defp require!(_false, message), do: raise(ArgumentError, message)

  defp bounded_depth?(_json, depth, _string, _escape) when depth > 8, do: false
  defp bounded_depth?(<<>>, _depth, _string, _escape), do: true

  defp bounded_depth?(<<_char, rest::binary>>, depth, true, true),
    do: bounded_depth?(rest, depth, true, false)

  defp bounded_depth?(<<?\\, rest::binary>>, depth, true, false),
    do: bounded_depth?(rest, depth, true, true)

  defp bounded_depth?(<<?", rest::binary>>, depth, string, false),
    do: bounded_depth?(rest, depth, not string, false)

  defp bounded_depth?(<<char, rest::binary>>, depth, false, false) when char in [?{, ?[],
    do: bounded_depth?(rest, depth + 1, false, false)

  defp bounded_depth?(<<char, rest::binary>>, depth, false, false) when char in [?}, ?]],
    do: bounded_depth?(rest, depth - 1, false, false)

  defp bounded_depth?(<<_char, rest::binary>>, depth, string, escape),
    do: bounded_depth?(rest, depth, string, escape)
end
