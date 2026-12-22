defmodule Ixway.Gateway.WorkContext do
  @moduledoc """
  The bounded, descriptive `x-ixway-work-context` client declaration.

  This is pure validation on at most 1 KiB, independent of extraction and
  project authorization. Canonical repositories exclude URL credentials;
  home prefixes are scrubbed before immutable provenance reaches the ledger.
  Invalid declarations cost attribution, never inference. An ordered JSON
  object detects duplicate fields instead of silently trusting the last one.
  """

  alias Ixway.Observe.Outputs.Parsers

  @keys ~w(name repository workspace)
  @limits %{"name" => 120, "repository" => 240, "workspace" => 400}
  @repository ~r/\A[a-zA-Z0-9.-]+\/[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.-]+\z/
  @controls ~r/[\p{Cc}<>]/u
  @max_bytes 1_024

  @doc "Accept exactly one JSON header, preserving absent versus invalid provenance."
  @spec parse(headers :: [String.t()]) :: :absent | :invalid | {:ok, map()}
  def parse([]), do: :absent

  def parse([value]) when is_binary(value) and byte_size(value) <= @max_bytes do
    with true <- String.valid?(value),
         {:ok, %Jason.OrderedObject{values: fields}} <-
           Jason.decode(value, objects: :ordered_objects, strings: :copy),
         true <- length(fields) == length(Enum.uniq_by(fields, &elem(&1, 0))),
         context = Map.new(fields),
         true <- valid?(context) do
      {:ok, sanitize(context)}
    else
      _invalid -> :invalid
    end
  end

  def parse(_headers), do: :invalid

  @doc "Read only a valid captured client declaration; other provenance grants no attribution."
  @spec from_provenance(provenance :: term()) :: map() | nil
  def from_provenance(%{
        "work_context" => %{"source" => "client_header", "context" => context}
      })
      when is_map(context) do
    if valid?(context), do: sanitize(context)
  end

  def from_provenance(_provenance), do: nil

  defp valid?(context) do
    map_size(context) in 1..3 and
      Enum.all?(context, fn {key, value} ->
        key in @keys and line?(value, @limits[key]) and field?(key, value)
      end)
  end

  defp line?(value, limit) when is_binary(value) and byte_size(value) <= limit do
    String.valid?(value) and String.trim(value) != "" and not Regex.match?(@controls, value)
  end

  defp line?(_value, _limit), do: false

  defp field?("repository", value) do
    Regex.match?(@repository, value) and
      Enum.all?(String.split(value, "/"), &(&1 not in [".", ".."]))
  end

  defp field?("workspace", value),
    do: Path.type(value) == :absolute or String.starts_with?(value, "~/")

  defp field?("name", _value), do: true

  defp sanitize(context) do
    Map.new(context, fn {key, value} -> {key, sanitize_field(key, String.trim(value))} end)
  end

  # `home` and `Users` can be legitimate repository owners or nested folders.
  # Only an actual workspace home prefix is a username; canonical repository
  # identifiers must never pass through the free-text scrubber.
  defp sanitize_field("repository", value), do: value
  defp sanitize_field("workspace", value), do: Parsers.workspace(value)
  defp sanitize_field("name", value), do: Parsers.scrub(value)
end
