defmodule Ixway.Observe.Routing.Escalation.Labels do
  @moduledoc """
  Versioned independent answer labels; see `docs/routing-qualification.md`.

  Legacy request-id/verdict maps are descriptive only. Version 1 freezes a
  policy generation and records provenance, adjudication and a session split.
  Source ownership is verified against recorded requests, never inferred from
  a label's claimed session. Validation does not certify reviewer independence.
  """
  alias Ixway.Observe.Routing.Escalation.Verdict
  @verdicts Verdict.values()
  @max_labels 10_000
  @max_bytes 8 * 1024 * 1024
  defstruct schema_version: 0, policy_generation: nil, rubric_version: nil, entries: %{}
  @type t :: %__MODULE__{}

  @doc "Loads and validates the independent labels in a bounded local file."
  @spec load!(String.t()) :: t()
  def load!(path) do
    case Ixway.BoundedFile.read(path, @max_bytes) do
      {:ok, contents} ->
        decode!(contents)

      {:error, :too_large} ->
        raise ArgumentError, "labels file exceeds 8 MiB"

      {:error, reason} ->
        raise ArgumentError, "could not read labels: #{:file.format_error(reason)}"
    end
  end

  @doc "Decodes the bounded JSON payload and checks its label schema."
  @spec decode!(binary()) :: t()
  def decode!(contents) when byte_size(contents) <= @max_bytes do
    case Jason.decode(contents, objects: :ordered_objects) do
      {:ok, value} -> value |> unique_objects!() |> normalize!()
      {:error, _} -> raise ArgumentError, "labels must contain valid JSON"
    end
  end

  def decode!(_), do: raise(ArgumentError, "labels file exceeds 8 MiB")

  @doc "Accepts a validated label set or normalizes the legacy or versioned representation."
  @spec normalize!(map() | t()) :: t()
  def normalize!(%__MODULE__{} = labels), do: labels

  def normalize!(%{"schema_version" => 1} = document) do
    ensure!(present?(document["policy_generation"]), "policy_generation is required")
    ensure!(document["rubric_version"] == "answer-quality@1", "unsupported rubric_version")
    entries = document["labels"]
    ensure!(is_list(entries), "labels must be an array")
    ensure!(length(entries) <= @max_labels, "too many labels (maximum 10000)")
    Enum.each(entries, &validate_entry!/1)
    ids = Enum.map(entries, & &1["request_id"])
    ensure!(Enum.uniq(ids) == ids, "duplicate label request_id")

    %__MODULE__{
      schema_version: 1,
      policy_generation: document["policy_generation"],
      rubric_version: document["rubric_version"],
      entries: Map.new(entries, &{&1["request_id"], &1})
    }
  end

  def normalize!(%{"schema_version" => _}),
    do: raise(ArgumentError, "unsupported label schema_version")

  def normalize!(labels) when is_map(labels) do
    ensure!(map_size(labels) <= @max_labels, "too many labels (maximum 10000)")

    ensure!(
      Enum.all?(labels, fn {id, verdict} -> uuid?(id) and verdict in @verdicts end),
      "invalid independent labels"
    )

    %__MODULE__{entries: Map.new(labels, fn {id, verdict} -> {id, %{"verdict" => verdict}} end)}
  end

  def normalize!(_), do: raise(ArgumentError, "labels must be a JSON object")

  @doc "Validate all document sources, including labels outside a report's selected window."
  @spec validate_sources!(t(), [map()]) :: :ok
  def validate_sources!(%__MODULE__{schema_version: 0}, _sources), do: :ok

  def validate_sources!(%__MODULE__{} = labels, sources) do
    by_id = Map.new(sources, &{&1.id, &1})

    splits =
      Enum.map(labels.entries, fn {id, entry} ->
        source = Map.get(by_id, id)
        ensure!(not is_nil(source), "label source request is missing: #{id}")

        ensure!(
          source.session_id == entry["session_id"] and
            source.virtual_key_id == entry["virtual_key_id"],
          "label session/key ownership mismatch: #{id}"
        )

        {{source.virtual_key_id, source.session_id}, entry["split"]}
      end)

    ensure!(
      Enum.all?(Enum.group_by(splits, &elem(&1, 0), &elem(&1, 1)), fn {_session, values} ->
        length(Enum.uniq(values)) == 1
      end),
      "tuning/held_out session split leakage"
    )

    :ok
  end

  @doc "Requires a versioned label set to match the observed generations."
  @spec validate_generation!(t(), [String.t()]) :: :ok
  def validate_generation!(%__MODULE__{schema_version: 0}, _generations), do: :ok

  def validate_generation!(labels, generations) do
    ensure!(
      Enum.all?(generations, &(&1 == labels.policy_generation)),
      "label policy generation mismatch"
    )

    :ok
  end

  defp validate_entry!(entry) when is_map(entry) do
    ensure!(
      valid_identity?(entry) and entry["verdict"] in @verdicts and
        entry["split"] in ["tuning", "held_out"] and
        entry["adjudication"] in ["pending", "confirmed"] and
        valid_provenance?(entry["provenance"]),
      "invalid independent labels: version 1 entry"
    )
  end

  defp validate_entry!(_), do: raise(ArgumentError, "invalid independent labels: version 1 entry")

  defp valid_identity?(entry),
    do:
      uuid?(entry["request_id"]) and present?(entry["session_id"]) and
        (is_nil(entry["virtual_key_id"]) or uuid?(entry["virtual_key_id"])) and
        Map.has_key?(entry, "virtual_key_id")

  defp valid_provenance?(provenance) when is_map(provenance),
    do:
      present?(provenance["reviewer"]) and present?(provenance["evidence_ref"]) and
        is_boolean(provenance["independent"])

  defp valid_provenance?(_), do: false

  defp unique_objects!(%Jason.OrderedObject{values: pairs}) do
    keys = Enum.map(pairs, &elem(&1, 0))
    ensure!(keys == Enum.uniq(keys), "duplicate JSON object key in labels")
    Map.new(pairs, fn {key, value} -> {key, unique_objects!(value)} end)
  end

  defp unique_objects!(values) when is_list(values), do: Enum.map(values, &unique_objects!/1)
  defp unique_objects!(value), do: value

  defp uuid?(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, canonical} -> value == canonical
      :error -> false
    end
  end

  defp uuid?(_), do: false
  defp present?(value), do: is_binary(value) and String.trim(value) != ""
  defp ensure!(true, _message), do: :ok
  defp ensure!(false, message), do: raise(ArgumentError, message)
end
