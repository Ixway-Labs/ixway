defmodule Ixway.Operator.ModelCard do
  @moduledoc """
  Bounded, versioned descriptive evidence imported with an exact model identity.

  A catalogue description is a claim about intended use, not verified endpoint
  support, a quality class or a success probability. Import snapshots it for
  review; neither discovery nor judge setup fetches arbitrary model-card URLs.
  Operator descriptions use the same shape and retain their evidence reference.
  """

  @fields %{"description" => 2_000, "evidence_ref" => 512, "revision" => 128}

  @doc "Builds a snapshot from an exact LLMDB row, or returns nil when no description exists."
  @spec from_catalogue(map()) :: map() | nil
  def from_catalogue(%{provider: provider, id: id, extra: %{"description" => text}})
      when (is_atom(provider) or is_binary(provider)) and provider not in [nil, false, true, ""] and
             is_binary(id) and id != "" and is_binary(text) do
    reference = "llmdb:#{provider}:#{id}"

    if String.valid?(text) and String.trim(text) != "" and
         valid_text?(reference, @fields["evidence_ref"]) do
      description = text |> String.trim() |> bounded_description()

      revision =
        {1, reference, description}
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      %{
        "description" => description,
        "evidence_ref" => reference,
        "revision" => "sha256:" <> revision
      }
    end
  end

  def from_catalogue(_row), do: nil

  @doc "Validates persisted snapshots without inventing evidence or silently truncating operator text."
  @spec validate!(term()) :: map()
  def validate!(value) when is_map(value) do
    if Map.keys(value) -- Map.keys(@fields) == [] and
         Enum.all?(@fields, fn {field, limit} -> valid_text?(value[field], limit) end) do
      value
    else
      raise ArgumentError,
            "model card requires description (up to 2000 bytes), evidence_ref (up to 512 bytes) " <>
              "and revision (up to 128 bytes), with no additional fields"
    end
  end

  def validate!(_value), do: raise(ArgumentError, "model card must be an object")

  defp valid_text?(value, limit),
    do:
      is_binary(value) and String.valid?(value) and byte_size(value) <= limit and
        String.trim(value) != ""

  defp bounded_description(text) when byte_size(text) <= 2_000, do: text
  defp bounded_description(text), do: text |> binary_part(0, 2_000) |> valid_prefix()

  defp valid_prefix(text) do
    if String.valid?(text),
      do: String.trim_trailing(text),
      else: text |> binary_part(0, byte_size(text) - 1) |> valid_prefix()
  end
end
