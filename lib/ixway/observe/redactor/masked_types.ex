defmodule Ixway.Observe.Redactor.MaskedTypes do
  @moduledoc """
  The `type` values redaction masks in a body, for the person running an
  export.

  A masked `type` usually means a provider added a word or an object that
  `Ixway.Observe.Redactor.Positions` doesn't list yet, and a fixture without it
  no longer exercises the parser that reads it. These are captured values, so
  they belong on the operator's terminal and never in the export.

  Only objects the protocol defines are searched. Nothing below a field that
  `Positions` doesn't list is reported, so tool input, metadata, a schema's
  example values and any new field a provider adds are left out. A path names
  listed fields only and shows `*` for a name an author chose.

  Some captured objects look the same as a provider's, and their `type` is
  reported. For example, a tool result can put an object of its own exactly
  where content blocks belong. So treat the output as captured data.
  """

  alias Ixway.Dialect.SSE
  alias Ixway.Observe.Redactor.Positions

  @typedoc "Where a value sat, as in `output[].action.type`, and the value."
  @type found :: {path :: String.t(), value :: String.t()}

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

  # As in the redactor, a list where none belongs is masked with its contents.
  defp walk(list, spec, path, found) when is_list(list) do
    inner = if match?({:each, _inner}, spec), do: elem(spec, 1), else: :mask
    Enum.reduce(list, found, &walk(&1, inner, ["[]" | path], &2))
  end

  defp walk(map, spec, _path, found)
       when is_map(map) and spec in [:mask, :arguments, :literal, :metadata],
       do: found

  defp walk(other, {:each, spec}, path, found), do: walk(other, spec, path, found)

  defp walk(map, {:named, spec}, path, found) when is_map(map) do
    Enum.reduce(map, found, fn {_name, inner}, found -> walk(inner, spec, ["*" | path], found) end)
  end

  defp walk(map, spec, path, found) when is_map(map) do
    Enum.reduce(map, found, fn {field, inner}, found ->
      name = if field == "type" or Positions.listed?(spec, map, field), do: field, else: "*"
      walk(inner, Positions.field(spec, map, field), [name | path], found)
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

  defp label(path) do
    path
    |> Enum.reverse()
    |> Enum.join(".")
    |> String.replace(".[]", "[]")
    |> String.replace_prefix("[].", "")
  end
end
