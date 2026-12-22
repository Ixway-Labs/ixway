defmodule Ixway.Observe.Extract.Pilot.Schema do
  @moduledoc """
  Frozen, configurable vocabulary for offline extraction experiments (ADR-0178).

  The shipped taxonomy is the control. Alternate schema files affect only the
  pilot, never production normalization or rollups. Insufficient evidence is a
  decision abstention, distinct from the taxonomy's `other` and `unknown`.
  """
  alias Ixway.Observe.Extract.{DecisionQuestions, Taxonomy}
  alias Ixway.Routing.Intelligence.Config

  @axes ~w(activities domains archetypes outcomes)

  @spec default() :: map()
  defdelegate default(), to: Ixway.Observe.Extract.DecisionQuestions

  @doc "Checks that the proposed offline vocabulary supplies the required axes and valid choices."
  @spec validate(schema :: term()) :: {:ok, map()} | {:error, atom()}
  def validate(schema) when is_map(schema) do
    valid =
      Enum.sort(Map.keys(schema)) == Enum.sort(["version" | @axes]) and
        text?(schema["version"], 128) and Enum.all?(@axes, &valid_axis?(schema[&1])) and
        Enum.all?(~w(activities domains archetypes), &Map.has_key?(schema[&1], "other")) and
        MapSet.new(Map.keys(schema["outcomes"])) ==
          MapSet.new(Enum.map(Taxonomy.outcomes(), & &1.name))

    if valid, do: {:ok, schema}, else: {:error, :invalid_schema}
  end

  def validate(_schema), do: {:error, :invalid_schema}

  defp valid_axis?(axis) when is_map(axis) and map_size(axis) in 2..128 do
    Enum.all?(axis, fn {name, definition} ->
      is_binary(name) and Regex.match?(~r/\A[a-z][a-z0-9_]{0,63}\z/, name) and
        name != "unknown" and text?(definition, 1_024)
    end)
  end

  defp valid_axis?(_axis), do: false

  defp text?(text, max),
    do: is_binary(text) and String.trim(text) != "" and byte_size(text) <= max

  @doc "Identifies the rubric and soft-product policy used to produce a set of answers."
  @spec fingerprint(schema :: map(), soft_products :: boolean()) :: String.t()
  def fingerprint(schema, soft_products),
    do:
      Config.fingerprint({
        "extraction-questions@1",
        schema,
        soft_products,
        DecisionQuestions.revision_material("turn", schema, soft_products),
        DecisionQuestions.revision_material("session", schema, soft_products)
      })

  @spec questions(kind :: String.t(), schema :: map(), soft_products :: boolean()) :: map()
  defdelegate questions(kind, schema, soft_products \\ false),
    to: Ixway.Observe.Extract.DecisionQuestions

  @spec effective(answer :: map(), item :: map()) :: String.t()
  defdelegate effective(answer, item), to: Ixway.Observe.Extract.DecisionQuestions

  @spec abstain() :: String.t()
  defdelegate abstain(), to: Ixway.Observe.Extract.DecisionQuestions
end
