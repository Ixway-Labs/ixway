defmodule IxwayWeb.TableFilters do
  @moduledoc """
  Normalizes inventory filters from a bookmarked scalar or checkbox selection.
  A single choice keeps its existing URL. An empty selection clears the filter.
  """

  @doc "Trims and deduplicates selected values, discarding empty or oversized entries."
  @spec values(raw :: term()) :: [String.t()]
  def values(raw) do
    for value <- List.wrap(raw),
        is_binary(value),
        value = String.trim(value),
        byte_size(value) in 1..256,
        uniq: true,
        do: value
  end

  @doc "Encodes a selection as nil, one value or a list for a bookmarked URL."
  @spec compact(values :: [String.t()]) :: nil | String.t() | [String.t()]
  def compact([]), do: nil
  def compact([value]), do: value
  def compact(values), do: values

  @doc "Keeps only requested filters with valid selections and compacts each value."
  @spec normalize(params :: map(), names :: [String.t()]) :: map()
  def normalize(params, names) do
    for name <- names, value = compact(values(params[name])), into: %{}, do: {name, value}
  end
end
