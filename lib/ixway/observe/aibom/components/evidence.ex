defmodule Ixway.Observe.AIBOM.Components.Evidence do
  @moduledoc "Component facts, provenance, usage totals and missing evidence in the bill of materials."

  alias Ixway.Observe.AIBOM.Sources

  @type part :: %{components: [map()], relationships: [map()], unknowns: [map()]}

  @empty %{components: [], relationships: [], unknowns: []}

  ## Identity

  @doc """
  A component's stable id: its kind and identifying parts, each part
  URL-encoded so `:` inside a model or backend id cannot make two different
  components collide. The same input always gives the same id.
  """
  @spec id(prefix :: String.t(), parts :: [String.t() | nil]) :: String.t()
  def id(prefix, parts),
    do: Enum.join([prefix | Enum.map(parts, &URI.encode_www_form(to_string(&1 || "")))], ":")

  ## Shared shapes

  @evidence %{
    unit: nil,
    count: 0,
    errors: nil,
    pending: nil,
    sessions: nil,
    first_seen: nil,
    last_seen: nil,
    input_tokens: nil,
    output_tokens: nil,
    tokens: nil,
    cost_usd: nil,
    estimated_cost_usd: nil,
    unpriced: nil,
    unpriced_unit: nil
  }

  @doc "Every key a component's `evidence` carries, in a stable order."
  @spec evidence_keys() :: [atom()]
  def evidence_keys,
    do: ~w(unit count errors pending sessions first_seen last_seen input_tokens output_tokens
           tokens cost_usd estimated_cost_usd unpriced unpriced_unit)a

  @doc "Builds a complete evidence record, leaving unmeasured fields unknown."
  @spec evidence(unit :: atom(), count :: non_neg_integer() | nil, fields :: keyword()) :: map()
  def evidence(unit, count, fields \\ []),
    do: @evidence |> Map.merge(Map.new(fields)) |> Map.merge(%{unit: unit, count: count || 0})

  @doc "Converts request usage and the distinct session count into component evidence."
  @spec request_evidence(usage :: map(), options :: [sessions: non_neg_integer() | nil]) :: map()
  def request_evidence(usage, sessions: sessions) do
    evidence(:requests, usage.requests,
      errors: usage.errors,
      sessions: sessions,
      first_seen: usage.first_at,
      last_seen: usage.last_at,
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      cost_usd: usage.cost_usd,
      estimated_cost_usd: Map.get(usage, :estimated_cost_usd),
      unpriced: usage.unpriced,
      unpriced_unit: :requests
    )
  end

  # Usage rows folded: counts add, unknown sums stay unknown when every
  # part is unknown, and money never becomes zero for want of a price.
  @doc "Combines request totals, preserving unavailable prices and token counts."
  @spec fold_usage(rows :: [map()]) :: map()
  def fold_usage(rows) do
    %{
      requests: sum(rows, :requests),
      errors: sum(rows, :errors),
      first_at: rows |> Enum.map(& &1.first_at) |> earliest(),
      last_at: rows |> Enum.map(& &1.last_at) |> latest(),
      input_tokens: sum_known(rows, :input_tokens),
      output_tokens: sum_known(rows, :output_tokens),
      cost_usd: sum_money(rows),
      estimated_cost_usd: sum_money(rows, :estimated_cost_usd),
      unpriced: sum(rows, :unpriced)
    }
  end

  @doc "Records which fact could not be established for the component and why."
  @spec unknown(subject :: String.t(), field :: atom(), reason :: atom(), detail :: String.t()) ::
          map()
  def unknown(subject, field, reason, detail),
    do: %{subject: subject, field: field, reason: reason, detail: detail}

  @doc "Marks a recorded value as observed when it is present."
  @spec observed(value :: term()) :: Sources.fact() | nil
  def observed(nil), do: nil
  def observed(value), do: %{value: value, basis: :observed}

  @doc "Marks a value derived from a stated rule when it is present."
  @spec inferred(value :: term()) :: Sources.fact() | nil
  def inferred(nil), do: nil
  def inferred(value), do: %{value: value, basis: :inferred}

  # A list fact, or nil when it is empty: an empty list would read as "none",
  # and the caller lists the field unknown instead.
  @doc "Records a nonempty set of observations without asserting absence from an empty list."
  @spec observed_list(values :: list()) :: Sources.fact() | nil
  def observed_list([]), do: nil
  def observed_list(values), do: observed(values)

  @doc "Omits absent facts while retaining observed false and zero values."
  @spec drop_nil(facts :: map()) :: map()
  def drop_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  @doc "Adds event counts, including rows that did not record any events."
  @spec sum(rows :: [map()], field :: atom()) :: number()
  def sum(rows, field), do: rows |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum()

  defp sum_known(rows, field) do
    case rows |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      values -> Enum.sum(values)
    end
  end

  defp sum_money(rows, field \\ :cost_usd) do
    case rows |> Enum.map(&Map.get(&1, field)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      values -> Enum.reduce(values, &Decimal.add/2)
    end
  end

  @doc "Takes the first known observation time across usage rows."
  @spec earliest(times :: [DateTime.t() | nil]) :: DateTime.t() | nil
  def earliest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.min(DateTime, fn -> nil end)
  @doc "Takes the last known observation time across usage rows."
  @spec latest(times :: [DateTime.t() | nil]) :: DateTime.t() | nil
  def latest(times), do: times |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

  @doc "Collects components and their accompanying relationships and unknowns."
  @spec merge(groups :: [map() | [map()]]) :: part()
  def merge(groups) do
    parts = List.flatten(groups)

    Enum.reduce(parts, @empty, fn part, acc ->
      %{
        components: [part.component | acc.components],
        relationships: part.relationships ++ acc.relationships,
        unknowns: part.unknowns ++ acc.unknowns
      }
    end)
  end
end
