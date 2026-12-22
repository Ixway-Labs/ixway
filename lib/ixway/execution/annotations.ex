defmodule Ixway.Execution.Annotations do
  @moduledoc "Append-only, project-scoped outcomes, feedback, and artifact metadata."

  alias Ixway.Execution.{Artifact, Feedback, Outcome, Project}
  alias Ixway.Repo

  @sources ~w(human deterministic business_system model_judge ixway_inferred)

  @doc "Appends a project-scoped outcome for an execution."
  @spec record_outcome(Project.t(), map()) :: {:ok, :created | :duplicate} | {:error, map()}
  def record_outcome(project, params) do
    with {:ok, trace_id} <- trace_id(params["trace_id"]),
         {:ok, name} <- required_string(params, "name"),
         {:ok, rubric_name} <- required_string(params, "rubric_name"),
         {:ok, rubric_version} <- required_string(params, "rubric_version"),
         {:ok, source} <- source(params),
         {:ok, eligible} <- boolean(params, "eligible"),
         {:ok, value_fields} <- outcome_value(params["value"]),
         {:ok, idempotency_key} <- idempotency(project.id, params),
         {:ok, observed_at} <- observed_at(params) do
      row =
        value_fields
        |> Map.merge(%{
          id: Ecto.UUID.generate(),
          project_id: project.id,
          trace_id: trace_id,
          name: name,
          unit: optional_string(params["unit"]),
          eligible: eligible,
          source_kind: source,
          rubric_name: rubric_name,
          rubric_version: rubric_version,
          evidence_ref: optional_string(params["evidence_ref"]),
          observed_at: observed_at,
          idempotency_key: idempotency_key,
          inserted_at: DateTime.utc_now()
        })

      insert(Outcome, row)
    end
  end

  @doc "Records feedback against its execution within the supplied project."
  @spec record_feedback(Project.t(), map()) :: {:ok, :created | :duplicate} | {:error, map()}
  def record_feedback(project, params) do
    with {:ok, trace_id} <- trace_id(params["trace_id"]),
         {:ok, span_id} <- optional_span_id(params["span_id"]),
         {:ok, name} <- required_string(params, "name"),
         {:ok, source} <- source(params),
         {:ok, score} <- optional_decimal(params["score"]),
         {:ok, idempotency_key} <- idempotency(project.id, params),
         {:ok, observed_at} <- observed_at(params) do
      insert(Feedback, %{
        id: Ecto.UUID.generate(),
        project_id: project.id,
        trace_id: trace_id,
        span_id: span_id,
        name: name,
        score: score,
        label: optional_string(params["label"]),
        comment: optional_string(params["comment"]),
        source_kind: source,
        rubric_version: optional_string(params["rubric_version"]),
        observed_at: observed_at,
        idempotency_key: idempotency_key,
        inserted_at: DateTime.utc_now()
      })
    end
  end

  @doc "Stores artifact metadata for an execution without importing its contents."
  @spec record_artifact(Project.t(), map()) :: {:ok, :created | :duplicate} | {:error, map()}
  def record_artifact(project, params) do
    with {:ok, trace_id} <- trace_id(params["trace_id"]),
         {:ok, span_id} <- optional_span_id(params["span_id"]),
         {:ok, name} <- required_string(params, "name"),
         {:ok, kind} <- required_string(params, "kind"),
         {:ok, content_hash} <- optional_hash(params["content_sha256"]),
         {:ok, metadata} <- bounded_map(params["metadata"]),
         {:ok, idempotency_key} <- idempotency(project.id, params),
         {:ok, observed_at} <- observed_at(params) do
      insert(Artifact, %{
        id: Ecto.UUID.generate(),
        project_id: project.id,
        trace_id: trace_id,
        span_id: span_id,
        name: name,
        kind: kind,
        uri: optional_string(params["uri"]),
        content_hash: content_hash,
        metadata: metadata,
        observed_at: observed_at,
        idempotency_key: idempotency_key,
        inserted_at: DateTime.utc_now()
      })
    end
  end

  defp insert(schema, row) do
    case Repo.insert_all(schema, [row],
           on_conflict: :nothing,
           conflict_target: [:project_id, :idempotency_key]
         ) do
      {1, _rows} -> {:ok, :created}
      {0, _rows} -> {:ok, :duplicate}
    end
  end

  defp outcome_value(value) when is_boolean(value),
    do: {:ok, %{value_type: "boolean", value_boolean: value}}

  defp outcome_value(value) when is_integer(value),
    do: {:ok, %{value_type: "number", value_number: Decimal.new(value)}}

  defp outcome_value(value) when is_float(value),
    do: {:ok, %{value_type: "number", value_number: Decimal.from_float(value)}}

  defp outcome_value(value) when is_binary(value),
    do: {:ok, %{value_type: "text", value_text: bound(value, 4_096)}}

  defp outcome_value(value) when is_map(value) or is_list(value) do
    if byte_size(Jason.encode!(value)) <= 16_384 do
      {:ok, %{value_type: "json", value_json: %{"value" => value}}}
    else
      {:error, %{"value" => "must encode to at most 16384 bytes"}}
    end
  end

  defp outcome_value(_invalid),
    do: {:error, %{"value" => "must be boolean, number, text, object, or list"}}

  defp trace_id(value), do: binary_id(value, 16, "trace_id")
  defp optional_span_id(nil), do: {:ok, nil}
  defp optional_span_id(value), do: binary_id(value, 8, "span_id")

  defp binary_id(value, size, field) when is_binary(value) do
    case Base.decode16(value, case: :mixed) do
      {:ok, id} when byte_size(id) == size ->
        if id == :binary.copy(<<0>>, size) do
          {:error, %{field => "must not be all zero"}}
        else
          {:ok, id}
        end

      _invalid ->
        {:error, %{field => "must be a #{size * 2}-character hexadecimal ID"}}
    end
  end

  defp binary_id(_invalid, size, field),
    do: {:error, %{field => "must be a #{size * 2}-character hexadecimal ID"}}

  defp required_string(params, field) do
    case params[field] do
      value when is_binary(value) and value != "" -> {:ok, bound(value, 255)}
      _invalid -> {:error, %{field => "is required"}}
    end
  end

  defp source(params) do
    case params["source_kind"] do
      source when source in @sources -> {:ok, source}
      _invalid -> {:error, %{"source_kind" => "is invalid"}}
    end
  end

  defp boolean(params, field) do
    case params[field] do
      value when is_boolean(value) -> {:ok, value}
      _invalid -> {:error, %{field => "must be a boolean"}}
    end
  end

  defp idempotency(project_id, params) do
    case params["idempotency_key"] do
      value when is_binary(value) and value != "" ->
        {:ok, :crypto.hash(:sha256, [project_id, ":", bound(value, 255)])}

      _invalid ->
        {:error, %{"idempotency_key" => "is required"}}
    end
  end

  defp observed_at(%{"observed_at" => value}) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _invalid -> {:error, %{"observed_at" => "must be ISO 8601"}}
    end
  end

  defp observed_at(_params), do: {:ok, DateTime.utc_now()}

  defp optional_decimal(nil), do: {:ok, nil}
  defp optional_decimal(value) when is_integer(value), do: {:ok, Decimal.new(value)}
  defp optional_decimal(value) when is_float(value), do: {:ok, Decimal.from_float(value)}

  defp optional_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _invalid -> {:error, %{"score" => "must be a number"}}
    end
  end

  defp optional_decimal(_invalid), do: {:error, %{"score" => "must be a number"}}

  defp optional_hash(nil), do: {:ok, nil}

  defp optional_hash(value) when is_binary(value) do
    case Base.decode16(value, case: :mixed) do
      {:ok, hash} when byte_size(hash) == 32 -> {:ok, hash}
      _invalid -> {:error, %{"content_sha256" => "must be a 64-character hexadecimal hash"}}
    end
  end

  defp optional_hash(_invalid),
    do: {:error, %{"content_sha256" => "must be a 64-character hexadecimal hash"}}

  defp optional_string(nil), do: nil
  defp optional_string(value) when is_binary(value), do: bound(value, 4_096)
  defp optional_string(_invalid), do: nil

  defp bounded_map(value) when is_map(value) do
    if byte_size(Jason.encode!(value)) <= 16_384 do
      {:ok, value}
    else
      {:error, %{"metadata" => "must encode to at most 16384 bytes"}}
    end
  end

  defp bounded_map(nil), do: {:ok, %{}}
  defp bounded_map(_invalid), do: {:error, %{"metadata" => "must be an object"}}
  defp bound(value, max) when byte_size(value) <= max, do: value
  defp bound(value, max), do: binary_part(value, 0, max)
end
