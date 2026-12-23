defmodule Ixway.Observe.Redactor.MaskedTypes do
  @moduledoc """
  The `type` values redaction masks in a body, for the person running an
  export.

  A masked `type` usually means a provider added a word or an object that
  `Ixway.Observe.Redactor.Positions` doesn't list yet, and a fixture without it
  no longer exercises the parser that reads it. These are captured values, so
  they belong on the operator's terminal and never in the export.

  Tool input, metadata and a schema's example values are the author's own
  objects. A `type` in there is content and isn't reported.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Redactor.{Names, Positions}

  @typedoc "Where a value sat, as in `output[].action.type`, and the value."
  @type found :: {path :: String.t(), value :: String.t()}

  @free_form ~w(input arguments metadata user default examples input_examples enum const)
  @masked [:mask, {:each, :mask}, :literal, {:each, :literal}, :metadata]

  @doc "The masked `type` values of a decoded request, repeats included."
  @spec request(body :: term()) :: [found()]
  def request(body), do: walk(body, {:each, :request}, [], [])

  @doc "The masked `type` values of any other decoded JSON body."
  @spec value(body :: term()) :: [found()]
  def value(list) when is_list(list), do: Enum.flat_map(list, &value/1)
  def value(body), do: walk(body, Positions.root(body), [], [])

  @doc "The masked `type` values in an event stream's JSON events."
  @spec sse(body :: binary()) :: [found()]
  def sse(body) do
    body
    |> SSE.parse_json()
    |> Enum.flat_map(fn
      %{json: nil, data: data} ->
        case Jason.decode(data) do
          {:ok, decoded} -> value(decoded)
          {:error, _reason} -> []
        end

      %{json: json} ->
        value(json)
    end)
  end

  defp walk(list, spec, path, found) when is_list(list) do
    inner = with {:each, inner} <- spec, do: inner
    Enum.reduce(list, found, &walk(&1, inner, ["[]" | path], &2))
  end

  defp walk(other, {:each, spec}, path, found), do: walk(other, spec, path, found)

  defp walk(map, {:named, spec}, path, found) when is_map(map) do
    Enum.reduce(map, found, fn {_name, inner}, found -> walk(inner, spec, ["*" | path], found) end)
  end

  defp walk(map, spec, path, found) when is_map(map) do
    Enum.reduce(map, found, fn {field, inner}, found ->
      inner_spec = Positions.field(spec, map, field)

      if field in @free_form and inner_spec in @masked,
        do: found,
        else: walk(inner, inner_spec, [field_label(field) | path], found)
    end)
  end

  defp walk(leaf, spec, path, found) when is_binary(leaf) do
    if type?(path) and not Positions.keep?(spec, leaf),
      do: [{label(path), leaf} | found],
      else: found
  end

  defp walk(_leaf, _spec, _path, found), do: found

  defp type?(["[]" | path]), do: type?(path)
  defp type?(path), do: match?(["type" | _above], path)

  defp field_label(field), do: if(Names.field?(field), do: field, else: "*")

  defp label(path) do
    path
    |> Enum.reverse()
    |> Enum.join(".")
    |> String.replace(".[]", "[]")
    |> String.replace_prefix("[].", "")
  end
end
